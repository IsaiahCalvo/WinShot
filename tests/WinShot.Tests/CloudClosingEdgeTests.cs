using System.Runtime.ExceptionServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Editor;
using Xunit;

namespace WinShot.Tests;

public class CloudClosingEdgeTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void PolygonClosingEdgePaintsCrownsWithoutAStraightStroke(bool filled)
    {
        Exception? error = null;
        var worker = new Thread(() =>
        {
            try { Verify(filled); }
            catch (Exception ex) { error = ex; }
        });
        worker.SetApartmentState(ApartmentState.STA);
        worker.Start();
        worker.Join();
        if (error is not null)
            ExceptionDispatchInfo.Capture(error).Throw();
    }

    private static void Verify(bool filled)
    {
        Point[] vertices = [new(44, 100), new(41, 151), new(72, 208), new(106, 244),
            new(336, 239), new(358, 133), new(301, 66), new(248, 46), new(173, 78)];
        var path = AnnotationFactory.CreatePolyShape(vertices, closed: true, Colors.Red,
            filled ? Colors.DeepSkyBlue : Colors.Transparent, 3, LineBorderStyle.Cloud);
        const int width = 410, height = 290;
        var canvas = new Canvas { Width = width, Height = height, Background = Brushes.White };
        canvas.Children.Add(path);
        canvas.Measure(new Size(width, height));
        canvas.Arrange(new Rect(0, 0, width, height));
        var bitmap = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(canvas);
        var pixels = new byte[width * height * 4];
        bitmap.CopyPixels(pixels, width * 4, 0);

        int red = 0;
        for (int x = 58; x < 160; x++)
        {
            int y = (int)Math.Round(100 - (x - 44) * 22.0 / 129);
            int offset = (y * width + x) * 4;
            if (pixels[offset + 2] > 190 && pixels[offset + 1] < 95 && pixels[offset] < 95)
                red++;
        }
        // Crown tips may cross the middle of the edge. The regression painted every pixel.
        Assert.InRange(red, 1, 30);
        Assert.Equal(filled, path.Data.FillContains(new Point(181, 150)));
    }
}
