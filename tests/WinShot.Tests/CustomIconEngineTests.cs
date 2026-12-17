using System.Diagnostics;
using System.Runtime.ExceptionServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Core;
using Xunit;
using Xunit.Abstractions;
using SD = System.Drawing;

namespace WinShot.Tests;

public class CustomIconEngineTests(ITestOutputHelper output)
{
    private static void Sta(Action action)
    {
        ExceptionDispatchInfo? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception e) { failure = ExceptionDispatchInfo.Capture(e); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        failure?.Throw();
    }

    private static ResourceDictionary Icons() => (ResourceDictionary)Application.LoadComponent(
        new Uri("/WinShot;component/Theme/SurveyToolIcons.xaml", UriKind.Relative));

    private static string[] Keys(ResourceDictionary resources) =>
        resources.Keys.OfType<string>().Where(k => k.StartsWith("SurveyIcon.", StringComparison.Ordinal)).Order(StringComparer.Ordinal).ToArray();

    private static readonly string[] Assets = typeof(SvgIcons).Assembly.GetManifestResourceNames()
        .Where(n => n.StartsWith("WinShot.Assets.quick-access-", StringComparison.Ordinal))
        .Select(n => n["WinShot.Assets.".Length..]).Order(StringComparer.Ordinal).ToArray();

    private sealed class Host : Control
    {
        public Host(FrameworkElement glyph)
        {
            Foreground = Brushes.White;
            AddVisualChild(glyph);
            Child = glyph;
        }

        public FrameworkElement Child { get; }
        protected override int VisualChildrenCount => 1;
        protected override Visual GetVisualChild(int index) => Child;
        protected override Size MeasureOverride(Size availableSize)
        {
            Child.Measure(availableSize);
            return Child.DesiredSize;
        }
        protected override Size ArrangeOverride(Size finalSize)
        {
            Child.Arrange(new Rect(finalSize));
            return finalSize;
        }
    }

    private static Host Layout(ResourceDictionary resources, string key)
    {
        var host = new Host((FrameworkElement)resources[key]);
        host.Measure(new Size(16, 16));
        host.Arrange(new Rect(0, 0, 16, 16));
        return host;
    }

    private (double Ms, long Bytes) Measure(string label, Action run, int rounds)
    {
        var samples = new (double Ms, long Bytes)[rounds];
        for (int i = 0; i < rounds; i++)
        {
            long before = GC.GetAllocatedBytesForCurrentThread();
            long start = Stopwatch.GetTimestamp();
            run();
            samples[i] = (Stopwatch.GetElapsedTime(start).TotalMilliseconds, GC.GetAllocatedBytesForCurrentThread() - before);
        }
        var median = samples.OrderBy(s => s.Ms).ElementAt(rounds / 2);
        output.WriteLine($"{label} {median.Ms:F4} ms {median.Bytes} bytes");
        return median;
    }

    [Fact]
    public void Benchmark() => Sta(() =>
    {
        void Svg()
        {
            foreach (var asset in Assets)
                if (SvgIcons.Get(asset, 24, SD.Color.CornflowerBlue) is null) throw new Exception(asset);
        }
        Measure("SVG first pass", Svg, 1);
        var cached = Measure("SVG cached", Svg, 101);
        Assert.Equal(0, cached.Bytes);
        Assert.True(cached.Ms < 5);
        // The old SVG backend warmed up WPF as a side effect. Initialize it explicitly
        // on both runs so first-use costs aren't charged only to the new Survey engine.
        var warmup = new Host(new FrameworkElement());
        warmup.Measure(new Size(16, 16));
        warmup.Arrange(new Rect(0, 0, 16, 16));
        Pixels(warmup.Child);
        var resources = Icons();
        var keys = Keys(resources);
        void Survey()
        {
            foreach (string key in keys) Layout(resources, key);
        }
        Measure("Survey first pass", Survey, 1);
        Measure("Survey create only", () =>
        {
            foreach (string key in keys) _ = resources[key];
        }, 21);
        var warm = Measure("Survey warm", Survey, 21);
        // Legacy median on this fixture was 1.39 MB. Leave room for slower CI hosts.
        Assert.True(warm.Bytes < 750_000);
        Assert.True(warm.Ms < 100);
        Measure("Survey raster", () =>
        {
            foreach (string key in keys) Pixels(Layout(resources, key).Child);
        }, 7);
    });

    // White 48px alpha totals from the original dictionary, in ordinal key order.
    // Allow subpixel differences between Windows rasterizer versions.
    private static readonly (string Name, int Alpha)[] Baseline =
    [
        ("AddCapture", 84280),
        ("AddImage", 134259),
        ("Arrow", 66742),
        ("ArrowBothEnds", 66326),
        ("Background", 122986),
        ("Callout", 116885),
        ("Camera", 123495),
        ("Check", 36106),
        ("ChevronDown", 27442),
        ("ChevronRight", 27410),
        ("Copy", 127645),
        ("CopyTo", 101191),
        ("Counter", 404991),
        ("Crop", 96346),
        ("Cursor", 84598),
        ("Download", 84876),
        ("DrawGroup", 142344),
        ("Duplicate", 146969),
        ("Effects", 124971),
        ("Ellipse", 88958),
        ("Eraser", 89516),
        ("ExtractText", 101992),
        ("Eyedropper", 98059),
        ("FillNone", 92184),
        ("FillQuarter", 145632),
        ("FillSolid", 257252),
        ("FitHeight", 127317),
        ("FitPage", 117404),
        ("FitScreen", 103032),
        ("FitWidth", 127317),
        ("FlipH", 95613),
        ("FlipV", 95861),
        ("Gear", 114884),
        ("Gif", 122757),
        ("Grip", 73800),
        ("Highlighter", 96576),
        ("Info", 97478),
        ("Keyboard", 122469),
        ("Lasso", 87054),
        ("Layers", 139472),
        ("Line", 40608),
        ("Lock", 104923),
        ("Magnifier", 84389),
        ("Minus", 23068),
        ("More", 21033),
        ("Pan", 123964),
        ("Paste", 119320),
        ("Pen", 88849),
        ("Photo", 150161),
        ("Pin", 98245),
        ("Pixelate", 109040),
        ("Play", 43589),
        ("Plus", 43836),
        ("Polygon", 122544),
        ("Polyline", 90002),
        ("Rect", 104440),
        ("Redo", 95610),
        ("Refresh", 73591),
        ("Rotate", 106321),
        ("Scissors", 101364),
        ("SelectAll", 116358),
        ("SelectBox", 90378),
        ("ShapeCloud", 89299),
        ("Shapes", 124257),
        ("Share", 85719),
        ("Sliders", 122058),
        ("SortAscending", 71532),
        ("SortDescending", 71534),
        ("Spotlight", 102325),
        ("TaskView", 134276),
        ("TextBox", 160278),
        ("TextGroup", 91268),
        ("TextSelect", 116479),
        ("Trash", 138432),
        ("Undo", 95069),
        ("Video", 86010),
        ("Warning", 99720),
    ];

    [Fact]
    public void EveryResourceIsOneUnboundVisualAndFollowsForeground() => Sta(() =>
    {
        var resources = Icons();
        Assert.Equal(Baseline.Select(b => "SurveyIcon." + b.Name), Keys(resources));
        foreach (var (name, alpha) in Baseline)
        {
            string key = "SurveyIcon." + name;
            var host = Layout(resources, key);
            var glyph = Assert.IsType<SurveyGlyph>(host.Child);
            Assert.NotSame(glyph, resources[key]);
            Assert.Equal(16, glyph.Width);
            Assert.Equal(16, glyph.Height);
            Assert.Equal(0, VisualTreeHelper.GetChildrenCount(glyph));
            Assert.False(BindingOperations.IsDataBound(glyph, SurveyGlyph.ForegroundProperty));
            foreach (var brush in new[] { Brushes.White, Brushes.Blue, Brushes.Red })
            {
                host.Foreground = brush;
                host.UpdateLayout();
                Assert.Same(brush, glyph.Foreground);
                byte[] pixels = Pixels(glyph);
                int total = 0;
                for (int i = 0; i < pixels.Length; i += 4)
                {
                    int a = pixels[i + 3];
                    total += a;
                    if (pixels[i] != a * brush.Color.B / 255 || pixels[i + 1] != a * brush.Color.G / 255 ||
                        pixels[i + 2] != a * brush.Color.R / 255)
                        Assert.Fail($"{name}: wrong color at pixel {i / 4} for {brush}");
                }
                Assert.True(Math.Abs(total - alpha) <= alpha * .02, $"{name}: expected {alpha}, got {total}");
            }
        }
    });

    internal static void AssertSurveyStrokeWeights() => Sta(() =>
    {
        var resources = Icons();
        int strokes = 0;
        foreach (var key in Keys(resources))
        {
            var glyph = Layout(resources, key).Child;
            Visit(VisualTreeHelper.GetDrawing(glyph)!, 1, key);
        }
        Assert.True(strokes > 0);

        void Visit(Drawing drawing, double scale, string key)
        {
            if (drawing is DrawingGroup group)
            {
                if (group.Transform is { } transform)
                    scale *= Math.Sqrt(Math.Abs(transform.Value.Determinant));
                foreach (Drawing child in group.Children) Visit(child, scale, key);
            }
            else if (drawing is GeometryDrawing { Pen: { } pen })
            {
                strokes++;
                Assert.True(Math.Abs(pen.Thickness * scale - 1) < .005, $"{key} paints {pen.Thickness * scale} px");
            }
        }
    });

    [Fact]
    public void SurveyStrokesPaintAtOnePixel() => AssertSurveyStrokeWeights();

    [Fact]
    public void EmbeddedAssetsHaveTintedAntialiasedInkAtEachButtonSize()
    {
        Assert.Equal(15, Assets.Length);
        foreach (string asset in Assets)
        foreach (int size in new[] { 16, 24, 32 })
        {
            var image = Assert.IsType<SD.Bitmap>(SvgIcons.Get(asset, size, SD.Color.Red));
            Assert.Equal(SD.Imaging.PixelFormat.Format32bppPArgb, image.PixelFormat);
            Assert.Same(image, SvgIcons.Get(asset, size, SD.Color.Red));
            var ink = SvgIcons.ContentExtent(asset)!.Value;
            var optical = SvgIcons.OpticalExtent(asset, size)!.Value;
            Assert.True(ink.Width > 0 && ink.Height > 0);
            int left = size, top = size, right = -1, bottom = -1, max = 0;
            bool antialiased = false;
            for (int y = 0; y < size; y++)
            for (int x = 0; x < size; x++)
            {
                var c = image.GetPixel(x, y);
                if (c.A == 0) continue;
                if (c is not { R: >= 254, G: 0, B: 0 }) Assert.Fail($"{asset} has an unexpected tint at {x},{y}");
                antialiased |= c.A < 255;
                max = Math.Max(max, c.A);
                left = Math.Min(left, x);
                top = Math.Min(top, y);
                right = Math.Max(right, x);
                bottom = Math.Max(bottom, y);
            }
            Assert.True(antialiased && max >= 150, $"{asset} at {size}px");
            Assert.InRange(Math.Abs(right - left + 1 - optical.Width), 0, 2.1);
            Assert.InRange(Math.Abs(bottom - top + 1 - optical.Height), 0, 2.1);
        }
    }

    [Fact]
    public void SvgBackendKeepsXmlAndPresentationCoreOutOfQuickAccess()
    {
        var source = System.IO.File.ReadAllText(System.IO.Path.Combine(
            TestPaths.RepoRoot(), "src", "WinShot", "Core", "SvgIcons.cs"));
        foreach (string dependency in new[] { "System.Xml", "XDocument", "System.Windows.Media", "RenderTargetBitmap", "Geometry.Parse" })
            Assert.DoesNotContain(dependency, source);
    }

    [Fact]
    public void SmoothCurvesReflectThePreviousHandleAndRelativeCommandsRepeat()
    {
        using var smooth = new SD.Drawing2D.GraphicsPath();
        using var explicitPath = new SD.Drawing2D.GraphicsPath();
        SvgIcons.AddPath(smooth, "m1 1 2 0 h2 v1 c1 2 3 2 4 0 s3 -2 4 0 q2 3 4 0 t4 0 z");
        SvgIcons.AddPath(explicitPath, "M1 1 L3 1 5 1 5 2 C6 4 8 4 9 2 10 0 12 0 13 2 Q15 5 17 2 19 -1 21 2 Z");
        Assert.Equal(explicitPath.PathTypes, smooth.PathTypes);
        Assert.Equal(explicitPath.PathPoints, smooth.PathPoints);
    }

    [Fact]
    public void RotatedArcsScaleRadiiAndHandleAdjacentFlags()
    {
        using var path = new SD.Drawing2D.GraphicsPath();
        SvgIcons.AddPath(path, "M10 0 A2 1 90 0110 20 a2 1 90 01 0 -20");
        using var copy = (SD.Drawing2D.GraphicsPath)path.Clone();
        copy.Flatten(null, .001f);
        var box = copy.GetBounds();
        Assert.Equal(5, box.Left, 2);
        Assert.Equal(15, box.Right, 2);
        Assert.Equal(0, box.Top, 2);
        Assert.Equal(20, box.Bottom, 2);
    }

    private static byte[] Pixels(Visual host)
    {
        var target = new RenderTargetBitmap(48, 48, 288, 288, PixelFormats.Pbgra32);
        target.Render(host);
        var bytes = new byte[48 * 48 * 4];
        target.CopyPixels(bytes, 48 * 4, 0);
        return bytes;
    }
}
