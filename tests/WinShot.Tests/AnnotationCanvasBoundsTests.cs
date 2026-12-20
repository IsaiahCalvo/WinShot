using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

public class AnnotationCanvasBoundsTests
{
    [Theory]
    [InlineData(-14.25, 30, -31, 0, 305, 172)]
    [InlineData(16, -4.25, 0, -21, 274, 193)]
    [InlineData(267.25, 40, 0, 0, 294, 172)]
    [InlineData(19, 168.25, 0, 0, 274, 195)]
    [InlineData(12, 45, 0, 0, 274, 172)]
    public void PadsOnlyCrossedEdgesInWholePixels(double x, double y, int left, int top, int width, int height)
    {
        var source = new Rect(0, 0, 274, 172);
        Assert.Equal(new Rect(left, top, width, height),
            EditorWindow.AnnotationCanvasBounds(source, new Rect(x, y, 10, 10)));
        Assert.Equal(source, EditorWindow.AnnotationCanvasBounds(source, Rect.Empty));
    }

    [CanvasEditorFact]
    public Task EditorGesturesAndHistoryKeepTheSourceAnchoredAndExportTheCurrentCanvas() =>
        IsolatedWpfTest.RunAsync<AnnotationCanvasBoundsTests>(RunEditorGesturesAsync);

    private static async Task RunEditorGesturesAsync()
    {
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            try
            {
                ThemeResources.EnsureLoaded();
                var settings = new SettingsService();
                settings.Current.EditorSnapping = false;
                var source = new SD.Bitmap(274, 172);
                using (var graphics = SD.Graphics.FromImage(source)) graphics.Clear(SD.Color.LightBlue);
                source.SetPixel(20, 20, SD.Color.Magenta);
                source.SetPixel(21, 20, SD.Color.Lime);
                var editor = new EditorWindow(source, settings, new HistoryService(settings))
                {
                    ShowInTaskbar = false,
                };
                try
                {
                    editor.Show();
                    Pump(editor);
                    ExerciseEditor(editor);
                }
                finally { editor.Close(); }
                finished.SetResult();
            }
            catch (Exception failure) { finished.SetException(failure); }
            finally
            {
                app.Shutdown();
                if (!app.Dispatcher.HasShutdownStarted) app.Dispatcher.InvokeShutdown();
            }
        });
        thread.IsBackground = true;
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await finished.Task.WaitAsync(TimeSpan.FromSeconds(45));
    }

    private static void ExerciseEditor(EditorWindow editor)
    {
        var canvas = (Canvas)editor.FindName("AnnotationCanvas");
        var viewport = (FrameworkElement)editor.FindName("Viewport");
        var readout = (TextBlock)editor.FindName("CanvasSizeReadout");
        Point anchor = canvas.TranslatePoint(new Point(), viewport);
        var original = new Rect(0, 0, 274, 172);
        Rect Bounds() => (Rect)Field("_canvasBounds").GetValue(editor)!;
        EditorWindow.PointerArgs At(Point p) => new(p, canvas.TranslatePoint(p, viewport));
        void Arm(EditorTool tool)
        {
            Field("_tool").SetValue(editor, tool);
            Invoke(editor, "Select", new object?[] { null });
        }
        void Drag(Point from, Point to)
        {
            editor.PointerDown(At(from));
            editor.PointerMove(At(to));
            Pump(editor);
            Assert.Equal(anchor, canvas.TranslatePoint(new Point(), viewport));
            editor.PointerUp(At(to));
            Pump(editor);
        }
        void VerifyOutput()
        {
            Rect active = Bounds();
            Assert.Equal($"{active.Width:0} × {active.Height:0} px", readout.Text);
            using var image = (SD.Bitmap)Invoke(editor, "Flatten")!;
            Assert.Equal(new SD.Size((int)active.Width, (int)active.Height), image.Size);
            int sourceX = 20 - (int)active.X, sourceY = 20 - (int)active.Y;
            Assert.Equal(SD.Color.Magenta.ToArgb(), image.GetPixel(sourceX, sourceY).ToArgb());
            Assert.Equal(SD.Color.Lime.ToArgb(), image.GetPixel(sourceX + 1, sourceY).ToArgb());
            Assert.Equal(SD.Color.LightBlue.ToArgb(), image.GetPixel(sourceX + 2, sourceY).ToArgb());
            void VerifyAutoFill(SD.Bitmap bitmap)
            {
                int edge = SD.Color.LightBlue.ToArgb();
                if (active.Left < 0) Assert.Equal(edge, bitmap.GetPixel(0, bitmap.Height / 2).ToArgb());
                if (active.Top < 0) Assert.Equal(edge, bitmap.GetPixel(bitmap.Width / 2, 0).ToArgb());
                if (active.Right > original.Right) Assert.Equal(edge, bitmap.GetPixel(bitmap.Width - 1, bitmap.Height / 2).ToArgb());
                if (active.Bottom > original.Bottom) Assert.Equal(edge, bitmap.GetPixel(bitmap.Width / 2, bitmap.Height - 1).ToArgb());
            }
            VerifyAutoFill(image);

            var output = Path.Combine(Path.GetTempPath(), $"winshot-canvas-{Guid.NewGuid():N}.png");
            try
            {
                ImageSaver.Save(image, output);
                using var saved = new SD.Bitmap(output);
                Assert.Equal(image.Size, saved.Size);
                VerifyAutoFill(saved);
            }
            finally { File.Delete(output); }
            using var payload = CaptureService.CreateNativeImageClipboardPayloadForTest(image, includePng: true);
            using var png = new MemoryStream(payload.CopyPngBytesForTest());
            using var copied = new SD.Bitmap(png);
            Assert.Equal(image.Size, copied.Size);
            VerifyAutoFill(copied);
        }

        foreach (var (from, to) in new[]
        {
            (new Point(-48, 52), new Point(72, 52)),
            (new Point(120, -30), new Point(120, 64)),
            (new Point(310, 80), new Point(210, 80)),
            (new Point(158, 198), new Point(158, 115)),
        })
        {
            Arm(EditorTool.Arrow);
            editor.PointerDown(At(from));
            editor.PointerMove(At(to));
            Pump(editor);
            Assert.NotEqual(original, Bounds());
            Assert.Equal(anchor, canvas.TranslatePoint(new Point(), viewport));
            editor.PointerUp(At(to));
            Pump(editor);
        }
        Rect all = Bounds();
        Assert.True(all.Left < -48 && all.Top < -30 && all.Right > 310 && all.Bottom > 198, all.ToString());
        VerifyOutput();
        using (var rendered = (SD.Bitmap)Invoke(editor, "Flatten")!)
        {
            // The left arrow's tail-to-head shaft crosses this exterior point.
            var ink = rendered.GetPixel(-30 - (int)all.Left, 52 - (int)all.Top);
            Assert.NotEqual(SD.Color.LightBlue.ToArgb(), ink.ToArgb());
        }

        // Highlighter backdrops must see the live margin, with no white layer
        // underneath when the editor hides the transparency checkerboard.
        var host = (Grid)editor.FindName("CanvasHost");
        var tiles = (StackPanel)editor.FindName("BaseTiles");
        var padding = (Border)editor.FindName("CanvasPadding");
        using (var backdrop = HighlighterBlend.BackdropUnder(host, tiles, canvas, null, all, original))
            Assert.Equal(SD.Color.LightBlue.ToArgb(), backdrop.GetPixel(0, 0).ToArgb());
        var visibility = padding.Visibility;
        try
        {
            padding.Visibility = Visibility.Hidden;
            using var clear = HighlighterBlend.BackdropUnder(host, tiles, canvas, null, all, original);
            Assert.Equal(0, clear.GetPixel(0, 0).A);
        }
        finally { padding.Visibility = visibility; }

        Invoke(editor, "DeleteSelected");
        Pump(editor);
        Assert.Equal(original.Bottom, Bounds().Bottom);
        Assert.Equal(all.Left, Bounds().Left);
        VerifyOutput();
        Replay(editor, "UndoAsync");
        Assert.Equal(all, Bounds());
        Replay(editor, "RedoAsync");
        Assert.Equal(original.Bottom, Bounds().Bottom);
        VerifyOutput();

        Arm(EditorTool.Select);
        Drag(new Point(-30, 52), new Point(-60, 52));
        Assert.True(Bounds().Left < all.Left);
        Rect moved = Bounds();
        Replay(editor, "UndoAsync");
        Assert.Equal(all.Left, Bounds().Left);
        Replay(editor, "RedoAsync");
        Assert.Equal(moved, Bounds());

        Arm(EditorTool.Select);
        Drag(new Point(-60, 52), new Point(42, 52));
        Assert.Equal(0, Bounds().Left);
        while (canvas.Children.Count > 0)
        {
            Invoke(editor, "Select", canvas.Children[canvas.Children.Count - 1]);
            Invoke(editor, "DeleteSelected");
            Pump(editor);
        }
        Assert.Equal(original, Bounds());
        VerifyOutput();

        Arm(EditorTool.Step);
        Drag(new Point(-28, 90), new Point(-26, 95));
        Assert.True(Bounds().Left < -26);
        Arm(EditorTool.Freehand);
        Drag(new Point(105, -22), new Point(150, 45));
        Assert.True(Bounds().Top < -22);
        Rect withInk = Bounds();
        Invoke(editor, "ZoomAt", new Point(viewport.ActualWidth / 2, viewport.ActualHeight / 2), 0.85);
        Pump(editor);
        Assert.Equal(withInk, Bounds());
        VerifyOutput();
    }

    private static FieldInfo Field(string name) =>
        typeof(EditorWindow).GetField(name, BindingFlags.Instance | BindingFlags.NonPublic)!;

    private static object? Invoke(EditorWindow editor, string name, params object?[] args) =>
        typeof(EditorWindow).GetMethod(name, BindingFlags.Instance | BindingFlags.NonPublic)!.Invoke(editor, args);

    private static void Replay(EditorWindow editor, string action)
    {
        ((Task)Invoke(editor, action)!).GetAwaiter().GetResult();
        Pump(editor);
    }

    private static void Pump(EditorWindow editor)
    {
        var frame = new DispatcherFrame();
        editor.Dispatcher.BeginInvoke(DispatcherPriority.ApplicationIdle, new Action(() => frame.Continue = false));
        Dispatcher.PushFrame(frame);
        editor.UpdateLayout();
    }

    private sealed class CanvasEditorFactAttribute : FactAttribute
    {
        public CanvasEditorFactAttribute()
        {
            if (Environment.GetEnvironmentVariable("WINSHOT_CANVAS_EDITOR_TEST") != "1")
                Skip = "Run separately on the hidden desktop with WINSHOT_CANVAS_EDITOR_TEST=1.";
        }
    }
}
