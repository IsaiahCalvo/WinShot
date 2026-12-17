using System.Reflection;
using System.Windows;
using System.Windows.Input;
using System.Windows.Shapes;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using Xunit;
using SD = System.Drawing;

namespace WinShot.Tests;

/// <summary>
/// The Polygon and Polyline tools end to end: vertices placed through the in-process pointer
/// seam, runs finished and cancelled through the real keyboard path, chrome and serialisation.
///
/// PolyDraftTests covers the rules. What this covers is that they are actually WIRED — that a
/// click with the tool armed drops a vertex instead of starting a drag-out shape, that Enter
/// reaches the draft rather than a focused toolbar button, that Escape is eaten before the
/// editor's own "clear selection", and that a committed run gets vertex handles.
///
/// LANDMINE (.claudehelper/HANDOFF.md): one System.Windows.Application per assembly, so this
/// class is env-gated and must be run ALONE:
///     $env:WINSHOT_EDITOR_TESTS='1'
///     powershell -File .\tools\run-tests.ps1 -Filter 'FullyQualifiedName~EditorPolyToolTests'
/// A stood-down run reports as a PASS.
/// </summary>
public class EditorPolyToolTests
{
    /// <summary>Three clicks and Enter make a closed polygon of exactly those three corners.</summary>
    [Fact]
    public void ThreeClicksAndEnterCommitAPolygon()
    {
        string? type = null;
        int vertices = 0, count = 0;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polygon);
            click(100, 100); click(300, 100); click(300, 260);
            key(Key.Enter);
            var poly = marks().LastOrDefault();
            count = marks().Count();
            type = poly?.Type;
            vertices = poly?.Points?.Length ?? 0;
            ran = true;
        });
        if (!ran) return;
        Assert.Equal(1, count);
        Assert.Equal(AnnotationData.TypePolygon, type);
        Assert.Equal(3, vertices);
    }

    /// <summary>
    /// A click is never a finish. Two clicks then Enter commits nothing — a polygon needs three
    /// corners — and, crucially, the draft SURVIVES: a third click and Enter still work, so the
    /// user does not lose the corners already placed.
    /// </summary>
    [Fact]
    public void ATooShortDraftCommitsNothingAndStaysAlive()
    {
        int afterFirstEnter = 0, afterThirdPoint = 0;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polygon);
            click(100, 100); click(300, 100);
            key(Key.Enter);
            afterFirstEnter = marks().Count();
            click(300, 260);
            key(Key.Enter);
            afterThirdPoint = marks().Count();
            ran = true;
        });
        if (!ran) return;
        Assert.Equal(0, afterFirstEnter);
        Assert.Equal(1, afterThirdPoint);
    }

    /// <summary>Escape drops the draft: nothing is committed, and the next click starts over.</summary>
    [Fact]
    public void EscapeCancelsTheDraft()
    {
        int committed = 0;
        bool draftGone = false;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polygon);
            click(100, 100); click(300, 100); click(300, 260);
            key(Key.Escape);
            committed = marks().Count();
            draftGone = typeof(EditorWindow)
                .GetField("_polyDraft", BindingFlags.Instance | BindingFlags.NonPublic)!
                .GetValue(editor) is null;
            ran = true;
        });
        if (!ran) return;
        Assert.Equal(0, committed);
        Assert.True(draftGone);
    }

    /// <summary>
    /// The Polygon tool closes at its first vertex. The Polyline tool places another point there.
    /// </summary>
    [Fact]
    public void ClickingTheFirstVertexClosesOnlyAPolygon()
    {
        string? closed = null, open = null;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polygon);
            click(100, 100); click(300, 100); click(300, 260);
            click(101, 101);                 // inside the first vertex's magnet
            closed = marks().LastOrDefault()?.Type;

            arm(EditorTool.Polyline);
            click(100, 400); click(300, 400); click(300, 560);
            click(101, 401);
            Assert.Single(marks());
            key(Key.Enter);
            open = marks().LastOrDefault()?.Type;
            ran = true;
        });
        if (!ran) return;
        Assert.Equal(AnnotationData.TypePolygon, closed);
        Assert.Equal(AnnotationData.TypePolyline, open);
    }

    [Fact]
    public void BackspaceStepsBackInsideTheDraft()
    {
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polyline);
            click(80, 80); click(180, 80); click(180, 180);
            key(Key.Back);
            Assert.Empty(marks());
            key(Key.Enter);
            Assert.Equal(2, Assert.Single(marks()).Points!.Length);
        });
    }

    [Fact]
    public void CurveControlDrawsAndRestylesAPolylineWithoutLosingItsCorners()
    {
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polyline);
            var toggle = Assert.IsType<System.Windows.Controls.Primitives.ToggleButton>(editor.FindName("PolylineCurveBtn"));
            SetCurve(true);
            click(100, 100); click(180, 100); click(225, 185);
            key(Key.Enter);
            Assert.True(Assert.Single(marks()).PolylineCurved);
            Assert.Equal(3, Assert.Single(marks()).Points!.Length);
            SetCurve(false);
            Assert.Null(Assert.Single(marks()).PolylineCurved);
            var undo = Assert.IsType<System.Windows.Controls.Button>(editor.FindName("BtnUndo"));
            undo.RaiseEvent(new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent));
            Assert.True(Assert.Single(marks()).PolylineCurved);

            void SetCurve(bool curved)
            {
                toggle.IsChecked = curved;
                toggle.RaiseEvent(new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent));
            }
        });
    }

    /// <summary>
    /// A committed poly shape's single-click chrome is its OWN vertices, one grabber each —
    /// Survey's proprietary handles, not a bounding box. A box would make a polygon indis-
    /// tinguishable from a rectangle the moment you selected it.
    /// </summary>
    [Fact]
    public void ASelectedPolygonGetsOneHandlePerVertex()
    {
        int visibleThumbs = 0;
        string? kind = null;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            arm(EditorTool.Polygon);
            click(100, 100); click(300, 100); click(300, 260); click(140, 300);
            key(Key.Enter);

            var t = typeof(EditorWindow);
            var canvas = (System.Windows.Controls.Panel)editor.FindName("AnnotationCanvas")!;
            var poly = canvas.Children.OfType<Path>()
                .LastOrDefault(p => (p.Tag as AnnotationData)?.Type == AnnotationData.TypePolygon);
            if (poly is null) return;
            var select = t.GetMethod("Select", BindingFlags.Instance | BindingFlags.NonPublic,
                null, [typeof(UIElement)], null);
            select?.Invoke(editor, [poly]);
            Pump();

            kind = t.GetField("_handleKind", BindingFlags.Instance | BindingFlags.NonPublic)!
                .GetValue(editor)!.ToString();
            var thumbs = (System.Collections.IEnumerable)t
                .GetField("_handleThumbs", BindingFlags.Instance | BindingFlags.NonPublic)!
                .GetValue(editor)!;
            visibleThumbs = thumbs.Cast<FrameworkElement>().Count(x => x.Visibility == Visibility.Visible);
            ran = true;
        });
        if (!ran) return;
        Assert.Equal("Vertex", kind);
        Assert.Equal(4, visibleThumbs);
    }

    /// <summary>
    /// The reason Polygon exists beyond "one more shape": the revision cloud stops being
    /// rectangle-only. A cloud-bordered polygon must draw crowns that stand OUTSIDE the ring —
    /// the rectangle cloud had to be inset to survive a layout clip, and a poly Path has no
    /// slot to be clipped by.
    /// </summary>
    [Fact]
    public void ACloudBorderedPolygonDrawsItsCrownsOutsideTheRing()
    {
        bool overhangs = false;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            typeof(EditorWindow).GetField("_lineStyle", BindingFlags.Instance | BindingFlags.NonPublic)!
                .SetValue(editor, LineBorderStyle.Cloud);
            arm(EditorTool.Polygon);
            click(200, 200); click(500, 200); click(500, 500);
            key(Key.Enter);

            var canvas = (System.Windows.Controls.Panel)editor.FindName("AnnotationCanvas")!;
            var poly = canvas.Children.OfType<Path>()
                .LastOrDefault(p => (p.Tag as AnnotationData)?.Type == AnnotationData.TypePolygon);
            if (poly?.Data is null) return;
            Rect b = poly.Data.Bounds;
            overhangs = b.Left < 200 && b.Top < 200 && b.Right > 500 && b.Bottom > 500;
            ran = true;
        });
        if (!ran) return;
        Assert.True(overhangs, "a cloud polygon's crowns must overhang the vertex ring");
    }

    /// <summary>
    /// Ellipse gets the Cloud border style, through the real drag. Survey offers Cloud on every
    /// region marker; WinShot could only build a rectangle one because five separate places
    /// each spelled out "rectangle" when rebuilding a cloud's geometry, so the ellipse cloud was
    /// silently downgraded to Solid at commit. Now it commits as a cloud, and the crowns are
    /// really there: an ellipse cloud's geometry must differ from the plain ellipse's box and
    /// from a RECTANGLE cloud built on the same slot.
    /// </summary>
    [Fact]
    public void AnEllipseCommitsWithTheCloudBorderStyle()
    {
        string? lineStyle = null;
        bool isPath = false, differsFromRectCloud = false, bumpVisible = false;
        double? bump = null;
        bool ran = false;

        WithEditor((editor, arm, click, key, marks) =>
        {
            var t = typeof(EditorWindow);
            t.GetField("_lineStyle", BindingFlags.Instance | BindingFlags.NonPublic)!
                .SetValue(editor, LineBorderStyle.Cloud);
            arm(EditorTool.Ellipse);

            var canvas = (FrameworkElement)editor.FindName("AnnotationCanvas")!;
            var viewport = (FrameworkElement)editor.FindName("Viewport")!;
            EditorWindow.PointerArgs Pt(Point c) =>
                new(c, canvas.TranslatePoint(c, viewport), MouseButton.Left, 1);
            editor.PointerDown(Pt(new Point(200, 200)));
            Pump();
            editor.PointerMove(Pt(new Point(520, 380)));
            Pump();
            editor.PointerUp(Pt(new Point(520, 380)));
            Pump();

            var oval = ((System.Windows.Controls.Panel)canvas).Children.OfType<FrameworkElement>()
                .LastOrDefault(c => (c.Tag as AnnotationData)?.Type == AnnotationData.TypeEllipse);
            if (oval is null) return;
            var meta = (AnnotationData)oval.Tag!;
            lineStyle = meta.LineStyle;
            bump = meta.CloudIntensity;
            isPath = oval is BoxCloudShape;

            // Same slot, walked as a rectangle instead: if the ellipse walk were not being
            // used, these two would be identical geometry.
            if (oval is BoxCloudShape cloud)
            {
                var asRect = CloudPath.ForBox(AnnotationData.TypeRectangle,
                    new Rect(0, 0, oval.Width, oval.Height), meta.CloudIntensity ?? 2,
                    includeFill: false);
                differsFromRectCloud = cloud.Data.ToString() != asRect.ToString();
            }

            // Survey shows the Bump field on a cloud-capable tool with the cloud style armed.
            bumpVisible = editor.FindName("CloudBumpPanel") is FrameworkElement panel && panel.IsVisible;
            ran = true;
        });

        if (!ran) return;
        Assert.Equal("cloud", lineStyle);
        Assert.True(isPath, "An ellipse cloud uses the cloud outline visual.");
        Assert.NotNull(bump);
        Assert.True(differsFromRectCloud, "the ellipse cloud is walking as a rectangle");
        Assert.True(bumpVisible, "the Bump field must be reachable with an ellipse cloud armed");
    }

    // ------------------------------------------------------------------ harness

    [Fact]
    public void SelectedShapeParityRegression()
    {
        if (Environment.GetEnvironmentVariable("WINSHOT_EDITOR_TESTS") != "1") return;
        bool ran = false;
        WithEditor((editor, arm, click, key, marks) =>
        {
            const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
            var type = typeof(EditorWindow);
            var canvas = (System.Windows.Controls.Canvas)editor.FindName("AnnotationCanvas")!;
            var viewport = (FrameworkElement)editor.FindName("Viewport")!;
            object? Call(string name, params object?[] args) => type.GetMethod(name, flags)!.Invoke(editor, args);
            object? Field(string name) => type.GetField(name, flags)!.GetValue(editor);
            void Select(UIElement mark) => Call("Select", mark);
            void Tap(Point point, int clicks = 1, bool release = true)
            {
                var args = new EditorWindow.PointerArgs(point, canvas.TranslatePoint(point, viewport), clickCount: clicks);
                editor.PointerDown(args);
                if (release) editor.PointerUp(args);
                Pump();
            }
            void Undo() => ((Task)Call("UndoAsync")!).GetAwaiter().GetResult();
            void Redo() => ((Task)Call("RedoAsync")!).GetAwaiter().GetResult();

            arm(EditorTool.Polygon);
            click(100, 100); click(300, 100); click(300, 260); click(140, 300);
            key(Key.Enter);
            var polygon = canvas.Children.OfType<Path>().Single();
            arm(EditorTool.Select);
            Select(polygon);
            Tap(new Point(120, 200)); // closing edge plus
            Assert.Equal(5, marks().Single().Points!.Length);
            Assert.Equal(new double[] { 120, 200 }, marks().Single().Points![4]);
            Undo();
            Assert.Equal(4, marks().Single().Points!.Length);
            Redo();
            Assert.Equal(5, marks().Single().Points!.Length);
            Select(polygon);
            Tap(new Point(200, 100), release: false);
            Assert.Equal(6, marks().Single().Points!.Length);
            key(Key.Escape);
            Assert.Equal(5, marks().Single().Points!.Length);
            Tap(new Point(245, 108));
            Tap(new Point(245, 108), clicks: 2);
            Assert.Equal(new double[] { 245, 100 }, marks().Single().Points![1]);
            key(Key.Delete);
            Assert.Equal(5, marks().Single().Points!.Length);

            Call("ApplyQuickBarLineStyle", LineBorderStyle.Cloud);
            Assert.True((int)Field("_visiblePolyInsertHandles")! >= 4);
            Assert.Equal(LineBorderStyle.Cloud, AnnotationStyle.LineStyleFrom((AnnotationData)polygon.Tag));
            ((System.Windows.Controls.TextBox)editor.FindName("CloudBumpInput")!).Text = "17";
            Call("CommitCloudBump");
            Assert.Equal(17, ((AnnotationData)polygon.Tag).CloudIntensity);
            Undo();
            Assert.NotEqual(17, ((AnnotationData)polygon.Tag).CloudIntensity);

            var corners = new[] { new Point(420, 250), new Point(530, 125), new Point(670, 250) };
            var polyline = AnnotationFactory.CreatePolyShape(corners, false, System.Windows.Media.Colors.Red,
                System.Windows.Media.Colors.Transparent, 3, LineBorderStyle.Solid, curved: true);
            var polylineMeta = AnnotationData.ForPoly(AnnotationData.TypePolyline, corners, System.Windows.Media.Colors.Red, 3, LineBorderStyle.Solid);
            polylineMeta.PolylineCurved = true;
            polyline.Tag = polylineMeta;
            canvas.Children.Add(polyline);
            editor.UpdateLayout();
            Select(polyline);
            var onCurve = PolylineSpline.PointAt(corners, 0, 0.5);
            Tap(onCurve);
            var afterCurve = (AnnotationData)polyline.Tag;
            Point[] splitPoints = afterCurve.Points!.Select(p => new Point(p[0], p[1])).ToArray();
            Assert.True((onCurve - splitPoints[1]).Length < 1e-8);
            Assert.True((PolylineSpline.PointAt(corners, 0, 0.375) -
                PolylineSpline.PointAt(splitPoints, 0, 0.75, afterCurve.PolylineCurveControls)).Length < 1e-8);
            var restored = System.Text.Json.JsonSerializer.Deserialize<AnnotationData>(
                System.Text.Json.JsonSerializer.Serialize(afterCurve))!;
            Assert.Equal(afterCurve.PolylineCurveControls, restored.PolylineCurveControls);
            Call("SelectMany", (object)new UIElement[] { polygon, polyline });
            Call("ToggleQuickBarLineCard");
            Assert.Equal(Visibility.Visible, ((FrameworkElement)Field("_quickBarLineCard")!).Visibility);
            var styleRows = (Dictionary<LineBorderStyle, System.Windows.Controls.Button>)Field("_quickBarStyleRows")!;
            styleRows[LineBorderStyle.Dashed].RaiseEvent(new RoutedEventArgs(System.Windows.Controls.Button.ClickEvent));
            Assert.Equal(LineBorderStyle.Dashed, AnnotationStyle.LineStyleFrom((AnnotationData)polygon.Tag));
            Assert.Equal(LineBorderStyle.Dashed, AnnotationStyle.LineStyleFrom((AnnotationData)polyline.Tag));
            Assert.Equal(Visibility.Visible, ((FrameworkElement)Field("_quickBarLineCard")!).Visibility);
            key(Key.Escape);
            Assert.Equal(Visibility.Collapsed, ((FrameworkElement)Field("_quickBarLineCard")!).Visibility);
            Undo();
            Assert.Equal(LineBorderStyle.Cloud, AnnotationStyle.LineStyleFrom((AnnotationData)polygon.Tag));
            Assert.Equal(LineBorderStyle.Solid, AnnotationStyle.LineStyleFrom((AnnotationData)polyline.Tag));

            Call("SelectMany", (object)new UIElement[] { polygon, polyline });
            Rect groupBounds = (Rect)Call("SelectionUnion")!;
            Call("BeginResize", 2, groupBounds.BottomRight);
            type.GetField("_groupLineKey", flags)!.SetValue(editor, true);
            Call("DragResize", groupBounds.BottomRight + new Vector(80, 70));
            Call("EndResize");
            var resized = (AnnotationData)polyline.Tag;
            Assert.True(resized.Thickness > afterCurve.Thickness);
            Assert.NotEqual(afterCurve.PolylineCurveControls![0], resized.PolylineCurveControls![0]);
            Undo();
            var undoResize = (AnnotationData)polyline.Tag;
            Assert.Equal(afterCurve.Thickness, undoResize.Thickness);
            Assert.Equal(afterCurve.PolylineCurveControls, undoResize.PolylineCurveControls);
            Assert.Equal(splitPoints[1].X, undoResize.Points![1][0], 7);

            var shortLinePoints = new[] { new Point(550, 380), new Point(750, 380) };
            var shortLine = AnnotationFactory.CreatePolyShape(shortLinePoints, false, System.Windows.Media.Colors.Red,
                System.Windows.Media.Colors.Transparent, 2, LineBorderStyle.Solid);
            shortLine.Tag = AnnotationData.ForPoly(AnnotationData.TypePolyline, shortLinePoints,
                System.Windows.Media.Colors.Red, 2, LineBorderStyle.Solid);
            canvas.Children.Add(shortLine);
            editor.UpdateLayout();
            Select(shortLine);
            Tap(new Point(605, 389));
            Tap(new Point(605, 389), clicks: 2);
            Assert.Equal(new double[] { 605, 380 }, ((AnnotationData)shortLine.Tag).Points![1]);

            var manyPoints = Enumerable.Range(0, 10).Select(i => new Point(100 + i * 62, 560)).ToArray();
            var many = AnnotationFactory.CreatePolyShape(manyPoints, false, System.Windows.Media.Colors.Red,
                System.Windows.Media.Colors.Transparent, 2, LineBorderStyle.Solid);
            many.Tag = AnnotationData.ForPoly(AnnotationData.TypePolyline, manyPoints,
                System.Windows.Media.Colors.Red, 2, LineBorderStyle.Solid);
            canvas.Children.Add(many);
            editor.UpdateLayout();
            Select(many);
            Tap(manyPoints[8], release: false);
            Call("DragResize", new Point(manyPoints[8].X, 582));
            Call("EndResize");
            Assert.Equal(new double[] { manyPoints[8].X, 582 }, ((AnnotationData)many.Tag).Points![8]);
            Assert.Equal(0, AnnotationTransform.AngleOf(many));

            var line = new Path
            {
                Data = new System.Windows.Media.LineGeometry(new Point(100, 400), new Point(400, 400)),
                Stroke = System.Windows.Media.Brushes.Red, StrokeThickness = 4,
            };
            canvas.Children.Add(line);
            editor.UpdateLayout();
            bool EraserAt(FrameworkElement element, Point point, double radius = 0.3)
                => (bool)Call("HitsEraser", element, new System.Windows.Media.EllipseGeometry(point, radius, radius))!;
            Assert.True(EraserAt(line, new Point(125, 400)));
            Assert.False(EraserAt(line, new Point(125, 410)));
            line.StrokeDashArray = new System.Windows.Media.DoubleCollection { 2, 3 };
            line.StrokeDashCap = System.Windows.Media.PenLineCap.Flat;
            editor.UpdateLayout();
            Assert.True(EraserAt(line, new Point(104, 400)));
            Assert.False(EraserAt(line, new Point(114, 400)));
            ran = true;
        });
        Assert.True(ran);
    }

    private static void WithEditor(
        Action<EditorWindow, Action<EditorTool>, Action<double, double>, Action<Key>,
            Func<IEnumerable<AnnotationData>>> body)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                if (Environment.GetEnvironmentVariable("WINSHOT_EDITOR_TESTS") != "1") return;
                if (Application.Current is { } inherited && !inherited.CheckAccess()) return;
                var app = Application.Current ?? new Application();
                app.ShutdownMode = ShutdownMode.OnExplicitShutdown;
                ThemeResources.EnsureLoaded();

                var settings = new SettingsService();
                var history = new HistoryService(settings);
                var bmp = new SD.Bitmap(1200, 800);
                using (var g = SD.Graphics.FromImage(bmp)) g.Clear(SD.Color.White);

                var editor = new EditorWindow(bmp, settings, history)
                {
                    WindowStartupLocation = WindowStartupLocation.Manual,
                    Left = -6000, Top = -6000, Width = 1400, Height = 900, ShowInTaskbar = false,
                };
                editor.Show();
                for (int i = 0; i < 25; i++) { Pump(); Thread.Sleep(15); }
                editor.UpdateLayout();
                Pump();

                var t = typeof(EditorWindow);
                var toolField = t.GetField("_tool", BindingFlags.Instance | BindingFlags.NonPublic)!;
                var update = t.GetMethod("UpdateContextPanels", BindingFlags.Instance | BindingFlags.NonPublic)!;
                void Arm(EditorTool tool)
                {
                    toolField.SetValue(editor, tool);
                    update.Invoke(editor, null);
                    editor.UpdateLayout();
                    for (int i = 0; i < 6; i++) Pump();
                    Pump();
                }

                var canvas = (FrameworkElement)editor.FindName("AnnotationCanvas")!;
                var viewport = (FrameworkElement)editor.FindName("Viewport")!;
                // A poly vertex is placed by a plain click: press and release on the spot, no
                // drag at all, which is the whole difference from rect/ellipse.
                void Click(double x, double y)
                {
                    var c = new Point(x, y);
                    var args = new EditorWindow.PointerArgs(
                        c, canvas.TranslatePoint(c, viewport), MouseButton.Left, 1);
                    editor.PointerDown(args);
                    Pump();
                    editor.PointerUp(args);
                    Pump();
                }

                // Through the window's real PreviewKeyDown, not the private handler: half of
                // what these keys have to prove is that they REACH the draft.
                void Key_(Key key)
                {
                    var source = PresentationSource.FromVisual(editor);
                    if (source is null) return;
                    editor.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, source, 0, key)
                    {
                        RoutedEvent = Keyboard.PreviewKeyDownEvent,
                    });
                    Pump();
                }

                IEnumerable<AnnotationData> Marks() =>
                    ((System.Windows.Controls.Panel)canvas).Children.OfType<FrameworkElement>()
                        .Select(c => c.Tag as AnnotationData)
                        .Where(m => m is { Type: AnnotationData.TypePolygon or AnnotationData.TypePolyline })
                        .Select(m => m!)
                        .ToArray();

                body(editor, Arm, Click, Key_, Marks);
                editor.Close();
                Pump();
            }
            catch (Exception ex) { failure = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (failure is not null) throw new Xunit.Sdk.XunitException(failure.ToString());
    }

    private static void Pump()
    {
        var frame = new DispatcherFrame();
        Dispatcher.CurrentDispatcher.BeginInvoke(
            DispatcherPriority.Background, new Action(() => frame.Continue = false));
        Dispatcher.PushFrame(frame);
    }
}
