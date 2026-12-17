using System.Diagnostics;
using WinShot.Ocr;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

public class OcrMultiDirectionTests(ITestOutputHelper output)
{
    private static void Label(SD.Bitmap image, string text, float x, float y, float degrees,
        int size = 32, bool dark = false, SD.Color? color = null, SD.FontStyle style = SD.FontStyle.Regular)
    {
        using var g = SD.Graphics.FromImage(image);
        using var font = new SD.Font("Segoe UI", size, style, SD.GraphicsUnit.Pixel);
        using var center = new SD.StringFormat { Alignment = SD.StringAlignment.Center, LineAlignment = SD.StringAlignment.Center };
        g.TextRenderingHint = SD.Text.TextRenderingHint.AntiAlias;
        g.TranslateTransform(x, y);
        g.RotateTransform(degrees);
        using var brush = new SD.SolidBrush(color ?? (dark ? SD.Color.White : SD.Color.Black));
        g.DrawString(text, font, brush, 0, 0, center);
    }

    private static SD.Bitmap Canvas(int width, int height, bool dark = false)
    {
        var image = new SD.Bitmap(width, height);
        using var g = SD.Graphics.FromImage(image);
        g.Clear(dark ? SD.Color.FromArgb(32, 34, 40) : SD.Color.White);
        return image;
    }

    private async Task<OcrCaptureResult> Read(SD.Bitmap image, string description, int? limit = null)
    {
        var clock = Stopwatch.StartNew();
        var result = await OcrService.ExtractAsync(image, joinLines: false);
        clock.Stop();
        output.WriteLine($"{description} took {clock.ElapsedMilliseconds} ms. Read [{result.Text}]");
        if (limit.HasValue) Assert.True(clock.ElapsedMilliseconds < limit, $"{description} took {clock.ElapsedMilliseconds} ms");
        Assert.Equal(string.Join(Environment.NewLine, result.Lines), result.Text);
        return result;
    }

    [Theory]
    [InlineData(0)]
    [InlineData(90)]
    [InlineData(180)]
    [InlineData(270)]
    [InlineData(30)]
    [InlineData(45)]
    [InlineData(60)]
    [InlineData(120)]
    [InlineData(135)]
    [InlineData(150)]
    [InlineData(210)]
    [InlineData(225)]
    [InlineData(240)]
    [InlineData(300)]
    [InlineData(315)]
    [InlineData(330)]
    [InlineData(27)]
    [InlineData(-37)]
    [InlineData(112)]
    [InlineData(205)]
    [InlineData(90, true)]
    [InlineData(217, true)]
    [InlineData(270, false, 13)]
    [InlineData(45, false, 14)]
    public async Task ReadsLabelOnce(int angle, bool dark = false, int size = 32)
    {
        using var image = Canvas(480, 460, dark);
        Label(image, "North Entrance", 220, 240, angle, size, dark);
        var result = await Read(image, $"{angle} degrees, {size}px, dark={dark}");
        Assert.Equal("North Entrance", Assert.Single(result.Lines), ignoreCase: true);
    }

    [Fact]
    public async Task MixedDirectionsKeepAllLabelsOnce()
    {
        using var image = Canvas(850, 540);
        Label(image, "Main Lobby", 200, 76, 0);
        Label(image, "West Hall", 750, 230, 90);
        Label(image, "South Exit", 340, 345, -37);
        var result = await Read(image, "Mixed");
        Assert.Equal(new[] { "Main Lobby", "South Exit", "West Hall" }, result.Lines.Order().ToArray());
    }

    [Theory]
    [InlineData("PARKING")]
    [InlineData("VERTICAL")]
    [InlineData("EXIT")]
    public async Task UprightLettersInAColumn(string label)
    {
        using var image = Canvas(110, 400);
        int y = 40;
        foreach (char letter in label)
        {
            Label(image, letter.ToString(), 55, y, 0);
            y += 44;
        }
        var result = await Read(image, "Stacked");
        Assert.Equal(label, result.Text, ignoreCase: true);
    }

    [Theory]
    [InlineData(90)]
    [InlineData(180)]
    [InlineData(270)]
    [InlineData(45)]
    public async Task BothBoxApisReturnOriginalPixelsInReadingOrder(int angle)
    {
        using var image = Canvas(540, 420);
        Label(image, "East Gate", 232, 168, angle);
        var words = await OcrService.ExtractWordLayoutAsync(image);
        Assert.Equal(new[] { "East", "Gate" }, words.Select(w => w.Text));
        Assert.All(words, w => Assert.Equal(0, w.Line));
        var boxes = await OcrService.ExtractWordBoxesAsync(image);
        Assert.Equal(words.Select(w => w.Box), boxes);
        var radians = angle * Math.PI / 180;
        int ink = 0, covered = 0;
        int[] hits = new int[2];
        for (int y = 0; y < image.Height; y++)
        for (int x = 0; x < image.Width; x++)
        {
            if (image.GetPixel(x, y).R > 100) continue;
            ink++;
            int index = (x - 232) * Math.Cos(radians) + (y - 168) * Math.Sin(radians) < 0 ? 0 : 1;
            if (boxes[index].Contains(x, y))
            {
                covered++;
                hits[index]++;
            }
        }
        Assert.All(hits, n => Assert.True(n > 100));
        Assert.True(covered > ink * .93, $"Only {covered}/{ink} dark pixels under the correct word");
        Assert.All(boxes, box =>
        {
            Assert.True(new SD.Rectangle(0, 0, image.Width, image.Height).Contains(box));
            Assert.InRange(Math.Max(box.Width, box.Height), 45, 90);
        });
    }

    [Theory]
    [InlineData("SERVICE ROOM", 180)]
    [InlineData("ROOM 204", 90)]
    [InlineData("Main Corridor", 330)]
    [InlineData("horizontal text", 180)]
    [InlineData("LEVEL THREE", 270)]
    [InlineData("Meeting Room", 13)]
    [InlineData("Storage 123", 171)]
    [InlineData("EXIT", 135)]
    [InlineData("ROTATED TEXT", 225)]
    [InlineData("Room 123", 205)]
    [InlineData("WinShot OCR", 180)]
    [InlineData("Vertical Text", 270)]
    [InlineData("HELLO WORLD", -37)]
    [InlineData("Small text", 112)]
    public async Task DifferentLabelStyles(string label, int angle)
    {
        using var image = Canvas(450, 400);
        Label(image, label, 225, 200, angle);
        var result = await Read(image, $"{label} {angle}");
        Assert.Equal(label, result.Text, ignoreCase: true);
    }

    [Fact]
    public async Task SameWordAtTwoLocationsIsNotADuplicate()
    {
        using var image = Canvas(560, 400);
        Label(image, "Fire Door", 155, 75, 0);
        Label(image, "Fire Door", 455, 230, 270);
        var result = await Read(image, "Two locations");
        Assert.Equal(new[] { "Fire Door", "Fire Door" }, result.Lines);
        var words = await OcrService.ExtractWordLayoutAsync(image);
        Assert.Equal(new[] { 0, 0, 1, 1 }, words.Select(w => w.Line));
    }

    [Fact]
    public async Task CloseCalloutsOnADrawing()
    {
        using var image = Canvas(620, 420);
        using (var g = SD.Graphics.FromImage(image))
        {
            g.DrawRectangle(SD.Pens.Black, 10, 10, 600, 400);
            g.DrawLine(SD.Pens.Black, 385, 10, 385, 410);
        }
        Label(image, "Main Lobby", 230, 90, 0, 26);
        Label(image, "West Hall", 350, 165, 90, 26);
        Label(image, "South Exit", 240, 200, 45, 26);
        Label(image, "North Entrance", 475, 315, 180, 22);
        var result = await Read(image, "Drawing");
        Assert.Equal(new[] { "Main Lobby", "North Entrance", "South Exit", "West Hall" }, result.Lines.Order().ToArray());
    }

    [Fact]
    public async Task OversizeDiagonalFitsTheEngineAndMapsToTheOriginal()
    {
        using var image = Canvas(3200, 3000);
        Label(image, "West Wing", 1600, 1500, 45, 460);
        var layout = await OcrService.ExtractWordLayoutAsync(image);
        Assert.Equal(new[] { "West", "Wing" }, layout.Select(w => w.Text));
        Assert.True(layout[0].Box.Contains(1200, 1100));
        Assert.True(layout[1].Box.Contains(2020, 1920));
    }

    [Fact]
    public async Task TightCornerCrop()
    {
        using var image = Canvas(240, 240, true);
        Label(image, "East Hall", 58, 58, 45, 30, true);
        var layout = await OcrService.ExtractWordLayoutAsync(image);
        Assert.Equal(new[] { "East", "Hall" }, layout.Select(w => w.Text));
        Assert.All(layout, w => Assert.True(new SD.Rectangle(0, 0, 240, 240).Contains(w.Box)));
    }

    [Fact]
    public async Task CodeAndRotatedTextInOneCrop()
    {
        using var image = Canvas(560, 460);
        var matrix = new ZXing.QrCode.QRCodeWriter().encode("lobby-qr", ZXing.BarcodeFormat.QR_CODE, 180, 180);
        for (int y = 0; y < 180; y++)
        for (int x = 0; x < 180; x++)
            if (matrix[x, y]) image.SetPixel(40 + x, 40 + y, SD.Color.Black);
        Label(image, "Main Lobby", 430, 210, 90);
        var result = await Read(image, "Code and text");
        Assert.Contains("lobby-qr", result.QrCodes);
        Assert.Equal("Main Lobby", result.Text);
    }

    [Fact]
    public async Task JoinedTextStillKeepsTheOriginalLines()
    {
        using var image = Canvas(620, 360);
        Label(image, "Main Lobby", 210, 84, 0);
        Label(image, "West Hall", 410, 245, 27);
        var result = await OcrService.ExtractAsync(image, joinLines: true);
        Assert.Equal(new[] { "Main Lobby", "West Hall" }, result.Lines);
        Assert.Equal("Main Lobby West Hall", result.Text);
    }

    [Theory]
    [InlineData(90)]
    [InlineData(180)]
    [InlineData(270)]
    [InlineData(45)]
    [InlineData(-37)]
    public async Task AdversarialGradient(int angle)
    {
        using var image = Canvas(420, 400);
        using (var g = SD.Graphics.FromImage(image))
        using (var brush = new SD.Drawing2D.LinearGradientBrush(new SD.Rectangle(0, 0, 420, 400),
            SD.Color.FromArgb(255, 246, 150), SD.Color.FromArgb(52, 90, 230), 0f))
            g.FillRectangle(brush, 0, 0, 420, 400);
        Label(image, "North Entrance", 210, 200, angle);
        Assert.Equal("North Entrance", (await Read(image, $"Gradient {angle}")).Text);
    }

    [Theory]
    [InlineData(90)]
    [InlineData(45)]
    public async Task AdversarialCard(int angle)
    {
        using var image = Canvas(420, 400);
        using (var g = SD.Graphics.FromImage(image))
            g.FillRectangle(SD.Brushes.DarkSlateBlue, 22, 24, 376, 352);
        Label(image, "Main Lobby", 210, 200, angle, dark: true);
        Assert.Equal("Main Lobby", (await Read(image, $"Card {angle}")).Text);
    }

    [Theory]
    [InlineData(90)]
    [InlineData(45)]
    public async Task AdversarialEqualLuminance(int angle)
    {
        using var image = Canvas(420, 400);
        using (var g = SD.Graphics.FromImage(image))
            g.Clear(SD.Color.FromArgb(0, 109, 109)); // Both colours have luminance 76.
        Label(image, "West Wing", 210, 200, angle, color: SD.Color.Red);
        Assert.Equal("West Wing", (await Read(image, $"Chroma {angle}")).Text);
    }

    [Theory]
    [InlineData("3F", 90)]
    [InlineData("3F", 180)]
    [InlineData("3F", 270)]
    [InlineData("3F", 45)]
    [InlineData("A1", 90)]
    [InlineData("A1", 180)]
    [InlineData("A1", 270)]
    [InlineData("A1", 45)]
    [InlineData("OK", 90)]
    [InlineData("OK", 180)]
    [InlineData("OK", 270)]
    [InlineData("OK", 45)]
    [InlineData("CR", 45)]
    [InlineData("42", 270)]
    [InlineData("A1", 45, 40)]
    [InlineData("A1", 45, 28)]
    [InlineData("A1", 45, 36)]
    [InlineData("3F", 45, 36)]
    [InlineData("OK", 45, 36)]
    public async Task AdversarialShortTag(string text, int angle, int size = 32)
    {
        using var image = Canvas(80, 80);
        Label(image, text, 40, 40, angle, size);
        Assert.Equal(text, (await Read(image, $"Tag {text} {angle} {size}")).Text);
    }

    [Theory]
    [InlineData(90)]
    [InlineData(180)]
    [InlineData(270)]
    [InlineData(45)]
    public async Task AdversarialMultiline(int angle)
    {
        using var image = Canvas(440, 420);
        Label(image, "ELECTRICAL\nROOM 204", 220, 210, angle);
        Assert.Equal(new[] { "ELECTRICAL", "ROOM 204" }, (await Read(image, $"Multiline {angle}")).Lines);
    }

    [Theory]
    [InlineData(45, 224, 152)]
    [InlineData(90, 232, 150)]
    public async Task AdversarialAdjacent(int angle, int x, int y)
    {
        using var image = Canvas(360, 300);
        Label(image, "Main Lobby", 144, 80, 0, 26);
        Label(image, "South Exit", x, y, angle, 26);
        Assert.Equal(new[] { "Main Lobby", "South Exit" }, (await Read(image, $"Adjacent {angle}")).Lines);
    }

    [Fact]
    public async Task AdversarialBlueprint()
    {
        using var image = Canvas(660, 520);
        using (var g = SD.Graphics.FromImage(image))
        {
            g.FillRectangle(SD.Brushes.LightSteelBlue, 20, 20, 620, 480);
            g.DrawRectangle(SD.Pens.Black, 20, 20, 620, 480);
            for (int x = 175; x < 640; x += 155) g.DrawLine(SD.Pens.SlateGray, x, 20, x, 500);
            for (int y = 180; y < 500; y += 160) g.DrawLine(SD.Pens.SlateGray, 20, y, 640, y);
        }
        Label(image, "Main Lobby", 97, 96, 0, 22);
        Label(image, "West Hall", 558, 100, 90, 24);
        Label(image, "South Exit", 250, 258, 45, 24);
        Label(image, "North Gate", 408, 412, 180, 22);
        Assert.Equal(new[] { "Main Lobby", "North Gate", "South Exit", "West Hall" },
            (await Read(image, "Blueprint")).Lines.Order().ToArray());
    }

    [Theory]
    [InlineData(-37)]
    [InlineData(180)]
    [InlineData(270)]
    public async Task AdversarialFaintLabelBelowBlockThreshold(int angle)
    {
        using var image = Canvas(340, 320);
        Label(image, "South Exit", 170, 160, angle, color: SD.Color.FromArgb(232, 232, 232));
        Assert.Equal("South Exit", (await Read(image, $"Faint {angle}")).Text);
    }

    [Theory]
    [InlineData("3F", 90)]
    [InlineData("OK", 45)]
    [InlineData("A1", 180)]
    public async Task AdversarialBoldTag(string text, int angle)
    {
        using var image = Canvas(80, 80);
        Label(image, text, 40, 40, angle, style: SD.FontStyle.Bold);
        var words = await OcrService.ExtractWordLayoutAsync(image);
        var word = Assert.Single(words);
        Assert.Equal(text, word.Text);
        Assert.True(word.Box.Contains(40, 40));
        Assert.True(new SD.Rectangle(0, 0, 80, 80).Contains(word.Box));
    }

    [Fact]
    public async Task AdversarialTouchingTag()
    {
        using var image = Canvas(80, 80);
        Label(image, "3", 40, 33, 90, style: SD.FontStyle.Bold);
        Label(image, "F", 40, 47, 90, style: SD.FontStyle.Bold);
        Assert.Equal("3F", (await Read(image, "Touching tag")).Text);
    }

    [Fact]
    public async Task AdversarialPauseIconIsNotATag()
    {
        using var image = Canvas(80, 80);
        using (var g = SD.Graphics.FromImage(image))
        {
            g.FillRectangle(SD.Brushes.Black, 19, 20, 14, 40);
            g.FillRectangle(SD.Brushes.Black, 46, 20, 14, 40);
        }
        Assert.Empty((await Read(image, "Pause icon")).Text);
    }

    [Fact]
    public async Task AdversarialSolidCardWithoutText()
    {
        using var image = Canvas(420, 400);
        using (var g = SD.Graphics.FromImage(image))
            g.FillRectangle(SD.Brushes.DarkSlateBlue, 22, 24, 376, 352);
        await OcrService.ExtractAsync(image, false);
        Assert.Empty((await Read(image, "Solid card", 500)).Text);
    }

    [Fact]
    public async Task BlankAndHorizontalStayFast()
    {
        using var image = Canvas(640, 360);
        await OcrService.ExtractAsync(image, false);
        Assert.Empty((await Read(image, "Blank", 500)).Text);
        Label(image, "Floor Plan", 220, 70, 0);
        Assert.Equal("Floor Plan", (await Read(image, "Horizontal", 500)).Text);
    }
}
