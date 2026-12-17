using System.Diagnostics;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

[Collection(nameof(ReleasePublishCollection))]
public class SurveyHandleAndCursorParityTests
{
    private const BindingFlags Private = BindingFlags.Instance | BindingFlags.NonPublic;

    [Theory]
    [InlineData(1)]
    [InlineData(1.25)]
    [InlineData(1.5)]
    [InlineData(2)]
    public void HandAndArrowInkAndNativeHotspots(double scale)
    {
        using var open = PanCursors.BuildHandBitmap(scale, false);
        using var closed = PanCursors.BuildHandBitmap(scale, true);
        Assert.Equal(32 * scale, open.Width);
        Assert.Equal(open.Size, closed.Size);
        int differences = 0;
        foreach (var image in new[] { open, closed })
        {
            int white = 0, dark = 0, soft = 0, edge = 0;
            for (int y = 0; y < image.Height; y++)
            for (int x = 0; x < image.Width; x++)
            {
                var p = image.GetPixel(x, y);
                if (p.A > 240 && p.R > 230) white++;
                if (p.A > 220 && p.R < 90) dark++;
                if (p.A is > 2 and < 45) soft++;
                if (p.A is > 50 and < 225) edge++;
                if (image == open && Math.Abs(p.A - closed.GetPixel(x, y).A) > 160) differences++;
            }
            Assert.True(white > 75 * scale * scale && dark > 22 * scale * scale &&
                edge > 18 * scale && soft > 12 * scale, $"white={white}, outline={dark}, edge={edge}, shadow={soft}");

            // No transparent cracks through the palm, including the thumb's join.
            for (int y = (int)(17 * scale); y <= 23 * scale; y++)
            for (int x = (int)(11 * scale); x <= 21 * scale; x++)
                Assert.True(image.GetPixel(x, y).A >= 245, $"gap at {x}, {y}");
            CheckHotspot(image == open ? PanCursors.Grab(scale) : PanCursors.Grabbing(scale),
                (int)Math.Round(17 * scale), (int)Math.Round(18 * scale));
        }
        Assert.True(differences > 40 * scale * scale);
        foreach (int angle in new[] { 0, 35, 90, 135 })
        {
            using var arrow = ResizeArrowCursors.BuildArrowBitmap(angle, scale);
            int center = arrow.Width / 2;
            var pixels = (from y in Enumerable.Range(0, arrow.Height)
                          from x in Enumerable.Range(0, arrow.Width) select arrow.GetPixel(x, y)).ToList();
            Assert.Contains(pixels, p => p.A is > 15 and < 230);
            Assert.Contains(pixels, p => p.A > 180 && p.R < 90);
            Assert.Contains(pixels, p => p.A > 230 && p.R > 200);
            CheckHotspot(Assert.IsType<Cursor>(ResizeArrowCursors.For(angle, scale)), center, center);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo
    {
        public int IsIcon, X, Y;
        public IntPtr Mask, Color;
    }

    [DllImport("user32.dll")]
    private static extern bool GetIconInfo(SafeHandle cursor, out IconInfo info);
    [DllImport("gdi32.dll")]
    private static extern bool DeleteObject(IntPtr bitmap);

    private static void CheckHotspot(Cursor cursor, int x, int y)
    {
        var handle = (SafeHandle)typeof(Cursor).GetProperty("Handle", Private)!.GetValue(cursor)!;
        Assert.True(GetIconInfo(handle, out var info));
        try { Assert.Equal((0, x, y), (info.IsIcon, info.X, info.Y)); }
        finally { DeleteObject(info.Mask); DeleteObject(info.Color); }
    }

    [Fact]
    public async Task RectangleScreenGeometryAndInk()
    {
        // Isolate the WPF Application singleton, as in EditorAlignmentAuditTests.
        const string marker = "WINSHOT_HANDLE_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(RectangleScreenGeometryAndInk)}",
                    "--Logger:console;verbosity=detailed" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            Assert.True(child.ExitCode == 0 && report.Contains("Passed " + GetType().FullName), report);
            return;
        }

        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            try
            {
                ThemeResources.EnsureLoaded();
                Motion.AnimationsEnabled = () => false;
                using var source = new SD.Bitmap(1200, 800);
                using (var g = SD.Graphics.FromImage(source)) g.Clear(SD.Color.White);
                var settings = new SettingsService();
                var editor = new EditorWindow(source, settings, new HistoryService(settings))
                    { Width = 1200, Height = 800, ShowInTaskbar = false };
                editor.Show();
                try
                {
                    editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
                    foreach (double zoom in new[] { 0.25, 0.5, 1, 2, 4, 8, 12, 16 })
                    foreach (double angle in new[] { 0, 35 })
                        Audit(editor, zoom, angle);
                    CheckSmallFrames(editor);
                }
                finally { editor.Close(); }
            }
            catch (Exception ex) { failure = ex; }
            finally { app.Shutdown(); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    private static void CheckSmallFrames(EditorWindow editor)
    {
        var canvas = (Canvas)editor.FindName("AnnotationCanvas");
        var frame = (Rectangle)editor.FindName("SelectionRect");
        var handles = (Canvas)editor.FindName("HandleLayer");
        object? Call(string name, params object?[] args) =>
            typeof(EditorWindow).GetMethod(name, Private)!.Invoke(editor, args);
        foreach (double zoom in new[] { .5, 1, 4, 8 })
        {
            Call("ApplyAnchoredScale", zoom);
            foreach (var (width, count) in new[] { (14, 1), (15, 4), (46, 4), (47, 8) })
            {
                var mark = new Rectangle
                {
                    Width = width / zoom, Height = 100 / zoom,
                    Tag = new AnnotationData { Type = AnnotationData.TypeRectangle },
                };
                Canvas.SetLeft(mark, 450.25);
                Canvas.SetTop(mark, 300.125);
                canvas.Children.Add(mark);
                Call("Select", mark);
                Call("OnViewChanged");
                editor.UpdateLayout();
                Assert.False(frame.IsVisible);
                Assert.Equal(count, handles.Children.OfType<Rectangle>().Count(t => t.IsVisible));
                Call("Select", (object?)null);
                canvas.Children.Remove(mark);
            }

            var ellipse = new Ellipse
            {
                Width = 180, Height = 100, Tag = new AnnotationData { Type = AnnotationData.TypeEllipse },
            };
            canvas.Children.Add(ellipse);
            Call("Select", ellipse);
            Call("OnViewChanged");
            editor.UpdateLayout();
            Assert.True(frame.IsVisible);
            Assert.Equal(2, frame.StrokeThickness * zoom, 5);
            Assert.Equal(new[] { 4d, 4d }, frame.StrokeDashArray.Select(d => d * frame.StrokeThickness * zoom));
            Call("Select", (object?)null);
            canvas.Children.Remove(ellipse);
        }
    }

    private static void Audit(EditorWindow editor, double zoom, double angle)
    {
        T Field<T>(string name) => (T)typeof(EditorWindow).GetField(name, Private)!.GetValue(editor)!;
        object? Call(string name, params object?[] args) =>
            typeof(EditorWindow).GetMethod(name, Private)!.Invoke(editor, args);
        var canvas = (Canvas)editor.FindName("AnnotationCanvas");
        var viewport = (Canvas)editor.FindName("SurfaceHost");
        var pan = (TranslateTransform)editor.FindName("ViewTranslate");
        Call("ApplyAnchoredScale", zoom);
        // Place fractional authored edges around the same screen region at every zoom.
        double w = 178.5 / zoom, h = 107.25 / zoom;
        var data = new AnnotationData
        {
            Type = AnnotationData.TypeRectangle, Color = "#FFFF9500", Thickness = 1,
            Rect = [600.27 - w / 2, 400.19 - h / 2, w, h], Angle = angle,
        };
        var shape = (FrameworkElement)ProjectSerializer.CreateElement(data, Array.Empty<BitmapSource>());
        shape.Tag = data;
        canvas.Children.Add(shape);
        AnnotationTransform.SetAngle(shape, angle);
        Call("Select", shape);
        Call("OnViewChanged");
        editor.UpdateLayout();
        var at = shape.TranslatePoint(new Point(w / 2, h / 2), viewport);
        pan.X += 180.25 - at.X;
        pan.Y += 180.5 - at.Y;
        editor.UpdateLayout();

        var bmp = new RenderTargetBitmap(360, 360, 96, 96, PixelFormats.Pbgra32);
        bmp.Render(viewport);
        if (Environment.GetEnvironmentVariable("WINSHOT_RENDER_OUT") is { Length: > 0 } dir)
        {
            var png = new PngBitmapEncoder();
            png.Frames.Add(BitmapFrame.Create(bmp));
            using var file = System.IO.File.Create(System.IO.Path.Combine(dir, $"handles-{zoom}-{angle}.png"));
            png.Save(file);
        }
        byte[] bytes = new byte[360 * 360 * 4];
        bmp.CopyPixels(bytes, 360 * 4, 0);
        string label = $"{zoom}x at {angle} degrees";
        Point Target(double x, double y) => shape.TranslatePoint(new Point(x, y), viewport);
        var targets = new[] { Target(0, 0), Target(w, 0), Target(w, h), Target(0, h),
            Target(w / 2, 0), Target(w, h / 2), Target(w / 2, h), Target(0, h / 2) };
        var thumbs = Field<List<Rectangle>>("_handleThumbs");
        var rotate = Field<Ellipse>("_rotateThumb");
        var glyph = Field<ContentControl>("_rotateIcon");
        var stem = Field<Line>("_rotateStem");
        var grip = Target(w / 2, -36 / zoom);

        void Check(FrameworkElement element, Point expected, double width, double height)
        {
            Assert.True(element.IsVisible, label);
            Point Screen(double x, double y) => element.TranslatePoint(new Point(x, y), viewport);
            var center = Screen(element.ActualWidth / 2, element.ActualHeight / 2);
            Assert.True((center - expected).Length < 0.05, $"{label} expected {expected}, got {center}");
            Assert.Equal(width, (Screen(element.ActualWidth, 0) - Screen(0, 0)).Length, 3);
            Assert.Equal(height, (Screen(0, element.ActualHeight) - Screen(0, 0)).Length, 3);
        }

        // Project painted pixels back onto the rotated local axes, independent of WPF's layout slot.
        void CheckInk(Point center, double width, double height, bool icon = false)
        {
            var unrotate = new RotateTransform(-angle);
            var bounds = Rect.Empty;
            int radius = (int)Math.Ceiling(Math.Max(width, height) / 2) + 2;
            for (int y = (int)center.Y - radius; y <= center.Y + radius; y++)
            for (int x = (int)center.X - radius; x <= center.X + radius; x++)
            {
                int p = (y * 360 + x) * 4;
                if (icon ? bytes[p] < 180 && bytes[p + 2] < 180 : bytes[p] - bytes[p + 2] > 63)
                    bounds.Union(unrotate.Transform(new Point(x + .5 - center.X, y + .5 - center.Y)));
            }
            Assert.True(!bounds.IsEmpty && Math.Abs(Math.Round(bounds.Width + 1) - width) <= 1 &&
                Math.Abs(Math.Round(bounds.Height + 1) - height) <= 1 &&
                Math.Abs(bounds.Left + bounds.Width / 2) <= 1 && Math.Abs(bounds.Top + bounds.Height / 2) <= 1,
                $"{label} at {center} expected {width}x{height}, painted bounds {bounds}");
        }
        for (int i = 0; i < targets.Length; i++)
        {
            var (width, height) = i < 4 ? (11, 11) : i is 4 or 6 ? (28, 8) : (8, 28);
            Check(thumbs[i], targets[i], width, height);
            CheckInk(targets[i], width, height);
            Assert.Equal(i, Call("HitTestHandle", viewport.TranslatePoint(targets[i], canvas)));
        }
        Check(rotate, grip, 20, 20);
        Check(glyph, grip, 14, 14);
        CheckInk(grip, 20, 20);
        // The black paths span 22 x 15 units inside the icon's 24-unit viewBox.
        CheckInk(grip, 13, 9, icon: true);
        Assert.Equal(int.MaxValue, Call("HitTestHandle", viewport.TranslatePoint(grip, canvas)));
        Assert.True(stem.IsVisible);
        Assert.True((stem.TranslatePoint(new Point(stem.X1, stem.Y1), viewport) - targets[4]).Length < .05);
        Assert.True((stem.TranslatePoint(new Point(stem.X2, stem.Y2), viewport) - grip).Length < .05);
        Assert.Equal(1, stem.StrokeThickness * zoom, 4);
        var middle = Target(w / 2, -18 / zoom);
        int mid = ((int)middle.Y * 360 + (int)middle.X) * 4;
        Assert.True(bytes[mid] is >= 200 and < 249 && bytes[mid] == bytes[mid + 2], $"{label} missing stem");
        Call("Select", (object?)null);
        canvas.Children.Remove(shape);
    }
}
