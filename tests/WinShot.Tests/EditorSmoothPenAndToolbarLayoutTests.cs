using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using Xunit;
using Path = System.Windows.Shapes.Path;

namespace WinShot.Tests;

public class EditorSmoothPenAndToolbarLayoutTests
{
    [Fact]
    public void IncrementalInkMatchesTheWholeArcAndSharesTangents()
    {
        var samples = Enumerable.Range(0, 49).Select(i =>
            new Point(100 + 60 * Math.Cos(i * Math.PI / 24), 100 + 60 * Math.Sin(i * Math.PI / 24))).ToArray();
        var stroke = new PaperInk.LiveStroke(samples[0]);
        foreach (var p in samples.Skip(1)) stroke.Append([p]);
        var figure = PaperInk.Centerline(samples).Figures.Single();
        Assert.Equal(figure.ToString(), stroke.Geometry.Figures.Single().ToString());
        Assert.Equal(samples[0], figure.StartPoint);
        var spans = figure.Segments.Cast<BezierSegment>().ToArray();
        Assert.Equal(samples[^1], spans[^1].Point3);
        for (int i = 1; i < spans.Length; i++)
        {
            var left = spans[i - 1].Point3 - spans[i - 1].Point2;
            var right = spans[i].Point1 - spans[i - 1].Point3;
            Assert.True(left.Length > 0 && (left - right).Length < 1e-8);
            Assert.InRange((spans[i].Point3 - new Point(100, 100)).Length, 59.7, 60.1);
        }
        Assert.True(PaperInk.Outline(samples, 4).FillContains(samples[8]));
    }

    [Fact]
    public void CornerAndDotSurviveAndSmallJitterIsFiltered()
    {
        var live = new PaperInk.LiveStroke(new Point());
        live.Append([new(0.1, 0.1), new(10, 0), new(10, 20)]);
        Assert.Equal(3, live.Points.Count);
        var spans = live.Geometry.Figures.Single().Segments.Cast<BezierSegment>().ToArray();
        Assert.Equal(new Point(10, 0), spans[0].Point3);
        Assert.Equal(0, spans[0].Point2.Y);
        Assert.Equal(10, spans[1].Point1.X);
        var dot = PaperInk.Outline([new Point(10, 10)], 10);
        Assert.Equal(new Rect(5, 5, 10, 10), dot.Bounds);
        Assert.False(dot.FillContains(new Point(6, 6)));
        var jitter = PaperInk.Centerline([new(0, 0), new(1, 0.3), new(2, 0)]);
        Assert.InRange(((BezierSegment)jitter.Figures[0].Segments[0]).Point3.Y, 0, 0.2);
    }

    [Fact]
    public void RestylingEnlargedInkCanReturnToOnePixel()
    {
        var ink = PaperInk.Restore([new Point(4, 8), new Point(80, 8)], 1, 1, null, 4);
        Assert.Equal(1, ink.Bounds.Height, 4);
        Assert.Equal(77, ink.Bounds.Width, 4);
    }

    [Theory]
    [InlineData("freehand")]
    [InlineData("highlighter")]
    public void ErasedStrokeSurvivesStretchAndProjectRoundTrip(string type) => OnSta(() =>
    {
        Point[] points = [new(10, 50), new(35, 35), new(60, 30), new(85, 35), new(110, 50)];
        Point[] gesture = [new(60, 10), new(60, 70)];
        var cut = InkCut.Capture(gesture, 12);
        var ink = PaperInk.Outline(points, 8);
        var erased = PaperInk.CullSlivers(PaperInk.SubtractStroke(ink, gesture, 12), 8);
        Assert.True(ink.FillContains(points[2]));
        Assert.False(erased.FillContains(points[2]));
        Assert.True(erased.FillContains(points[1]));
        Assert.True(erased.FillContains(points[3]));

        var matrix = new Matrix(2, 0, 0, 1.5, 5, 8);
        var meta = AnnotationData.ForStroke(type, points.Select(p => matrix.Transform(p)), Colors.Blue, 16);
        meta.PenAspect = 0.75;
        meta.InkScale = 2;
        meta.InkCuts = [cut.Transform(matrix)];
        string file = System.IO.Path.GetTempFileName();
        try
        {
            using var bitmap = new System.Drawing.Bitmap(240, 100);
            ProjectSerializer.Save(file, bitmap, new ProjectDocument { Annotations = [meta] }, []);
            var (source, doc, images) = ProjectSerializer.Load(file);
            using var loaded = source;
            var restored = Assert.IsType<Path>(ProjectSerializer.CreateElement(doc.Annotations.Single(), images));
            foreach (int i in new[] { 0, 1, 2, 3, 4 })
                Assert.Equal(i != 2, restored.Data.FillContains(matrix.Transform(points[i])));
            Assert.Equal(erased.Bounds.Width * 2, restored.Data.Bounds.Width, 1);
            Assert.Equal(erased.Bounds.Height * 1.5, restored.Data.Bounds.Height, 1);
        }
        finally { System.IO.File.Delete(file); }
    });

    [Fact]
    public void SpectrumAndHueRespectKeyboardStepsAndLimits()
    {
        double h = 120, s = 0.4, v = 0.5;
        bool Press(System.Windows.Input.Key key, bool hue = false) =>
            ColorPickerMath.Adjust(key, hue, ref h, ref s, ref v);
        Assert.True(Press(Key.Right));
        Assert.Equal(0.41, s, 6);
        Assert.True(Press(Key.PageDown));
        Assert.Equal(0.4, v, 6);
        Assert.True(Press(Key.End, true));
        Assert.Equal(360, h);
        Assert.True(Press(Key.Right, true));
        Assert.Equal(360, h);
        Assert.True(Press(Key.PageDown, true));
        Assert.Equal(350, h);
        Assert.True(Press(Key.Home));
        Assert.Equal(0, s);
        Assert.False(Press(Key.Tab));
    }

    private static void OnSta(Action action)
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
        if (error != null) throw new Xunit.Sdk.XunitException(error.ToString());
    }

    // Run this class alone with WINSHOT_EDITOR_TESTS=1 on the hidden desktop.
    [Fact]
    public void OpeningToolsKeepsTheFittedImageBelowTheBandAndLiveInkIsCurved()
    {
        if (Environment.GetEnvironmentVariable("WINSHOT_EDITOR_TESTS") != "1") return;
        OnSta(() =>
        {
            var app = Application.Current ?? new Application();
            app.ShutdownMode = ShutdownMode.OnExplicitShutdown;
            ThemeResources.EnsureLoaded();
            var settings = new SettingsService();
            settings.Current.EditorZoomMode = "Fit";
            settings.Current.EraserPartial = true;
            using var bitmap = new System.Drawing.Bitmap(600, 2400);
            var editor = new EditorWindow(bitmap, settings, new HistoryService(settings))
            {
                Width = 1200, Height = 740, ShowInTaskbar = false,
            };
            editor.Show();
            try
            {
                var timeout = System.Diagnostics.Stopwatch.StartNew();
                while (!editor.InitialCaptureReady.IsCompleted && timeout.Elapsed < TimeSpan.FromSeconds(10))
                {
                    editor.Dispatcher.Invoke(() => { }, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
                    Thread.Sleep(5);
                }
                Assert.True(editor.InitialCaptureReady.IsCompleted);
                var viewport = (Grid)editor.FindName("Viewport");
                var canvas = (Canvas)editor.FindName("AnnotationCanvas");
                var bar = (Border)editor.FindName("EditorGroupBar");
                void Click(string name)
                {
                    ((Button)editor.FindName(name)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                    editor.UpdateLayout();
                }
                foreach (string mode in new[] { "Open", "FitToView", "FitToHeight" })
                {
                    if (mode != "Open")
                        typeof(EditorWindow).GetMethod(mode, BindingFlags.NonPublic | BindingFlags.Instance)!.Invoke(editor, null);
                    editor.UpdateLayout();
                    var top = canvas.TranslatePoint(new Point(), viewport);
                    Assert.True(top.Y >= 0);
                    Assert.True(canvas.TranslatePoint(new Point(0, 2400), viewport).Y <= viewport.ActualHeight + 0.5);
                    foreach (string name in new[] { "DrawGroupBtn", "ShapeGroupBtn", "TextGroupBtn",
                                 "EffectsGroupBtn", "ImageGroupBtn", "CropUtilityBtn" })
                    {
                        Click(name);
                        if (name == "ImageGroupBtn")
                            Assert.True(((StackPanel)editor.FindName("ImageGroupPanel")).IsVisible);
                        else
                            Assert.True(bar.IsVisible, name);
                        Assert.Equal(top, canvas.TranslatePoint(new Point(), viewport));
                        double bottom = bar.TranslatePoint(new Point(0, bar.Height), viewport).Y;
                        Assert.True(top.Y > bottom, $"{mode} {name}: image {top.Y}, toolbar bottom {bottom}");
                    }
                    Click("CropUtilityBtn");
                    ((RadioButton)editor.FindName("SelectToolBtn")).IsChecked = true;
                }
                foreach (string name in new[] { "FreehandToolBtn", "HighlighterToolBtn" })
                {
                    ((RadioButton)editor.FindName(name)).IsChecked = true;
                    EditorWindow.PointerArgs At(Point p, Point[]? samples = null) =>
                        new(p, canvas.TranslatePoint(p, viewport), canvasSamples: samples);
                    editor.UpdateLayout();
                    var tool = typeof(EditorWindow).GetField("_tool", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(editor);
                    Assert.Equal(name, $"{tool}ToolBtn");
                    editor.PointerDown(At(new Point(40, 150)));
                    Assert.True(canvas.Children.Count > 0, $"{name} failed to start");
                    editor.PointerMove(At(new Point(160, 150), [new(80, 130), new(120, 130), new(160, 150)]));
                    var live = Assert.IsType<Path>(canvas.Children[canvas.Children.Count - 1]);
                    Assert.Contains(Assert.IsType<PathGeometry>(live.Data).Figures[0].Segments,
                        segment => segment is BezierSegment or QuadraticBezierSegment or PolyBezierSegment);
                    editor.PointerUp(At(new Point(160.1, 150)));
                    var ink = Assert.IsType<Path>(canvas.Children[canvas.Children.Count - 1]);
                    Assert.Equal(160.1, Assert.IsType<AnnotationData>(ink.Tag).Points![^1][0]);
                    ((RadioButton)editor.FindName("EraserToolBtn")).IsChecked = true;
                    if (name == "HighlighterToolBtn")
                        AnnotationTransform.Apply(ink, new Vector(170, 50), 90, new Point(100, 130));
                    Point World(double x, double y) => ink.RenderTransform.Transform(new Point(x, y));
                    editor.PointerDown(At(World(100, 90)));
                    editor.PointerMove(At(World(100, 180)));
                    editor.PointerUp(At(World(100, 180)));
                    Assert.Single(((AnnotationData)ink.Tag).InkCuts!);
                    Assert.False(ink.Data.FillContains(new Point(100, 128)));
                    Click("BtnUndo");
                    Assert.Null(((AnnotationData)ink.Tag).InkCuts);
                    Click("BtnRedo");
                    Assert.Single(((AnnotationData)ink.Tag).InkCuts!);
                    canvas.Children.Clear();
                }

                ((RadioButton)editor.FindName("FreehandToolBtn")).IsChecked = true;
                var start = new Point(40, 150);
                editor.PointerDown(new EditorWindow.PointerArgs(start, canvas.TranslatePoint(start, viewport)));
                typeof(EditorWindow).GetMethod("ZoomAt", BindingFlags.NonPublic | BindingFlags.Instance)!
                    .Invoke(editor, [new Point(), 1.0]);
                Assert.IsType<AnnotationData>(Assert.IsType<Path>(canvas.Children[0]).Tag);
                canvas.Children.Clear();

                ((RadioButton)editor.FindName("PolygonToolBtn")).IsChecked = true;
                Assert.True(((FrameworkElement)editor.FindName("ColorWellStrokeRing")).IsVisible);
                var color = typeof(EditorWindow).GetField("_color", BindingFlags.NonPublic | BindingFlags.Instance)!;
                color.SetValue(editor, Colors.Teal);
                Click("ColorWellBtn");
                Assert.Equal(Colors.Teal, color.GetValue(editor));
                ((System.Windows.Controls.Primitives.Popup)editor.FindName("ColorPickerPopup")).IsOpen = false;

                ((RadioButton)editor.FindName("SelectToolBtn")).IsChecked = true;
                foreach (string button in new[] { "SelectBoxModeBtn", "SelectLassoModeBtn" })
                {
                    ((RadioButton)editor.FindName(button)).IsChecked = true;
                    editor.PointerDown(new EditorWindow.PointerArgs(new(30, 30), default));
                    editor.PointerMove(new EditorWindow.PointerArgs(new(150, 70), default));
                    Assert.True(editor.HandleMarqueeKey(Key.Space, false));
                    var trail = button == "SelectBoxModeBtn"
                        ? (System.Windows.Shapes.Shape)editor.FindName("DragRect")
                        : (System.Windows.Shapes.Shape)typeof(EditorWindow)
                            .GetField("_lassoPath", BindingFlags.NonPublic | BindingFlags.Instance)!.GetValue(editor)!;
                    Assert.True(trail.StrokeDashArray.Count > 0);
                    Assert.True(editor.HandleMarqueeKey(Key.Space, true));
                    Assert.True(trail.StrokeDashArray.Count > 0);
                    Assert.True(editor.HandleMarqueeKey(Key.Space, false));
                    Assert.True(trail.StrokeDashArray is not { Count: > 0 });
                    Assert.True(editor.HandleMarqueeKey(Key.Escape, false));
                    Assert.False(trail.IsVisible);
                    Assert.False(editor.HandleMarqueeKey(Key.Space, false));
                }
            }
            finally { editor.Close(); }
        });
    }
}
