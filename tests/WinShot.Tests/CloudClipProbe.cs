using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Editor;
using Xunit;

namespace WinShot.Tests;

/// <summary>Checks actual offscreen ink beyond the authored dimensions of each box cloud.</summary>
public class CloudClipProbe
{
    [Theory]
    [InlineData(AnnotationData.TypeRectangle, 1.0)]
    [InlineData(AnnotationData.TypeRectangle, 4.0)]
    [InlineData(AnnotationData.TypeRectangle, 12.0)]
    [InlineData(AnnotationData.TypeEllipse, 1.0)]
    [InlineData(AnnotationData.TypeEllipse, 4.0)]
    [InlineData(AnnotationData.TypeEllipse, 12.0)]
    public void CloudCrownsAreNotClippedToTheirLayoutBox(string type, double strokeWidth)
    {
        const double W = 320, H = 180;
        Rect geom = default, ink = default;
        double crownDepth = 0;
        string note = "";

        var thread = new Thread(() =>
        {
            var shape = (BoxCloudShape)AnnotationFactory.CreateBoxShape(type, new Rect(0, 0, W, H),
                Colors.Black, Colors.Transparent, strokeWidth, LineBorderStyle.Cloud);
            geom = shape.Data.Bounds;

            // Give it plenty of room so nothing but the shape's own layout can clip it.
            const int pad = 60;
            var host = new Canvas { Width = W + 2 * pad, Height = H + 2 * pad, Background = Brushes.White };
            Canvas.SetLeft(shape, pad);
            Canvas.SetTop(shape, pad);
            host.Children.Add(shape);
            host.Measure(new Size(host.Width, host.Height));
            host.Arrange(new Rect(0, 0, host.Width, host.Height));
            host.UpdateLayout();

            int pw = (int)host.Width, ph = (int)host.Height;
            var rtb = new RenderTargetBitmap(pw, ph, 96, 96, PixelFormats.Pbgra32);
            rtb.Render(host);
            var px = new byte[pw * ph * 4];
            rtb.CopyPixels(px, pw * 4, 0);

            int minX = pw, minY = ph, maxX = -1, maxY = -1;
            for (int y = 0; y < ph; y++)
                for (int x = 0; x < pw; x++)
                {
                    int i = (y * pw + x) * 4;
                    // Anything appreciably darker than the white ground is ink.
                    if (px[i] < 200 && px[i + 1] < 200 && px[i + 2] < 200)
                    {
                        if (x < minX) minX = x;
                        if (y < minY) minY = y;
                        if (x > maxX) maxX = x;
                        if (y > maxY) maxY = y;
                    }
                }
            ink = maxX < 0 ? Rect.Empty
                : new Rect(minX - pad, minY - pad, maxX - minX + 1, maxY - minY + 1);

            // Scallop depth along the TOP edge: for each column across the middle two thirds
            // of the box, find the first inked row; a cloud's crowns make that vary, a clipped
            // cloud is a flat line and makes it constant.
            int lo = int.MaxValue, hi = int.MinValue;
            for (int x = pad + (int)W / 6; x < pad + (int)W * 5 / 6; x++)
            {
                for (int y = 0; y < ph; y++)
                {
                    int i = (y * pw + x) * 4;
                    if (px[i] < 200 && px[i + 1] < 200 && px[i + 2] < 200)
                    {
                        if (y < lo) lo = y;
                        if (y > hi) hi = y;
                        break;
                    }
                }
            }
            crownDepth = hi > lo ? hi - lo : 0;

            string? dir = Environment.GetEnvironmentVariable("WINSHOT_RENDER_OUTPUT");
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
                var enc = new PngBitmapEncoder();
                enc.Frames.Add(BitmapFrame.Create(rtb));
                using var fs = File.Create(System.IO.Path.Combine(dir, $"cloud-clip-{type}-w{strokeWidth}.png"));
                enc.Save(fs);
            }
            note = $"{type} stroke={strokeWidth}  geometry={geom}  paintedInk={ink}  crownDepth={crownDepth:F1}";
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();

        Assert.True(ink.Left < -2 && ink.Top < -2 && ink.Right > W + 2 && ink.Bottom > H + 2,
            $"the cloud's crowns do not extend outside its authored box: {note}");

        // And the crowns must actually BE crowns: a clipped cloud also fills its box, as a
        // rectangle with flat edges, so filling the box is not on its own proof of anything.
        // A clipped edge measures exactly 0.0 here, so any real variation separates the two.
        // The bar is low on purpose rather than tuned: the raster measure shrinks as the pen
        // fattens (at stroke 12 a 28-unit scallop is nearly filled by its own stroke, and the
        // first-ink row varies by only 3 px) and that is the pen, not a clip.
        Assert.True(crownDepth > 2,
            $"the top edge is flat — the crowns are clipped, not drawn. depth={crownDepth:F1} {note}");
    }
}
