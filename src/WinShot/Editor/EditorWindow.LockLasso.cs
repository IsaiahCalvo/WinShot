using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace WinShot.Editor;

/// <summary>
/// Two of Survey's selection tools: Lock (right-click → Lock / Unlock) and Lasso select (Alt+V,
/// or right-click the Select button). The lasso catches the marks lying wholly inside the loop
/// you draw; Shift adds to the selection and Alt takes away, as with the box.
/// </summary>
public partial class EditorWindow
{
    private bool _lassoSelect;
    private readonly List<Point> _lassoPoints = new();
    private Path? _lassoPath;

    private static bool IsLocked(UIElement el) =>
        el is FrameworkElement { Tag: AnnotationData { Locked: true } };

    /// <summary>Whether any picked mark is locked (Survey: a locked mark in the pick stops the move).</summary>
    private bool SelectionLocked() => SelectionList().Any(IsLocked);

    /// <summary>The primary picked mark is locked, so a toolbar control must not restyle it.</summary>
    private bool SelectedIsLocked => _selected is not null && IsLocked(_selected);

    /// <summary>Locks every picked mark, or unlocks them all when any is locked. One undo step.</summary>
    private void ToggleSelectionLock()
    {
        var picked = SelectionList().OfType<FrameworkElement>().Where(fe => fe.Tag is AnnotationData).ToArray();
        if (picked.Length == 0) return;
        bool lockIt = !picked.Any(IsLocked);
        var before = picked.Select(fe => ((AnnotationData)fe.Tag).Locked).ToArray();
        void Apply(bool? value)
        {
            foreach (FrameworkElement fe in picked) ((AnnotationData)fe.Tag).Locked = value;
            UpdateSelectionVisual();
            UpdateContextPanels();
        }
        Push(new EditorAction(
            undo: () =>
            {
                for (int i = 0; i < picked.Length; i++) ((AnnotationData)picked[i].Tag).Locked = before[i];
                UpdateSelectionVisual();
                UpdateContextPanels();
            },
            redo: () => Apply(lockIt ? true : null)));
    }

    /// <summary>Box select (V) or lasso select (Alt+V). Both arm the Select tool.</summary>
    private void SetLassoSelect(bool lasso)
    {
        LeaveTextSelect();
        _lassoSelect = lasso;
        SyncSelectModeButtons();
        CheckToolButton(EditorTool.Select);
        string label = lasso ? "Lasso select" : "Select";
        SelectToolBtn.ToolTip = ToolTipWithKey(label, lasso ? "Alt+V" : "V");
        System.Windows.Automation.AutomationProperties.SetName(SelectToolBtn, label);
    }

    private void WireSelectModeMenu()
    {
        var menu = new ContextMenu { Style = (Style)FindResource("DarkContextMenu") };
        var itemStyle = (Style)FindResource("DarkMenuItem");
        var box = new MenuItem { Header = "Box select", InputGestureText = "V", Style = itemStyle, IsCheckable = true };
        var lasso = new MenuItem { Header = "Lasso select", InputGestureText = "Alt+V", Style = itemStyle, IsCheckable = true };
        var text = new MenuItem { Header = "Text select", InputGestureText = "Shift+V", Style = itemStyle, IsCheckable = true };
        box.Click += (_, _) => SetLassoSelect(false);
        lasso.Click += (_, _) => SetLassoSelect(true);
        text.Click += (_, _) => EnterTextSelect();
        menu.Opened += (_, _) =>
        {
            box.IsChecked = !_lassoSelect && !_textSelectMode;
            lasso.IsChecked = _lassoSelect && !_textSelectMode;
            text.IsChecked = _textSelectMode;
        };
        menu.Items.Add(box);
        menu.Items.Add(lasso);
        menu.Items.Add(text);
        SelectToolBtn.ContextMenu = menu;
        WireTextSelect();
    }

    private void BeginLasso(Point start)
    {
        _lassoPoints.Clear();
        _lassoPoints.Add(start);
    }

    private void AddLassoPoint(Point p)
    {
        if (_lassoPoints.Count > 0 && (p - _lassoPoints[^1]).Length * _zoom < 2) return;
        _lassoPoints.Add(p);
        DrawLasso();
    }

    private void DrawLasso()
    {
        if (!_marqueeArmed || _lassoPoints.Count < 2) return;
        if (_lassoPath is null)
        {
            _lassoPath = new Path
            {
                IsHitTestVisible = false,
                Stroke = new SolidColorBrush(Color.FromArgb(0xCC, 0x00, 0x64, 0xFF)),
                Fill = new SolidColorBrush(Color.FromArgb(0x26, 0x00, 0x64, 0xFF)),
            };
            InteractionCanvas.Children.Add(_lassoPath);
        }
        _lassoPath.StrokeThickness = 1 / _zoom;
        // Survey getLassoModeFromTrail: the first sideways travel of 5 px picks the mode, as
        // the box does. Right = Window (blue, solid: only what is wholly inside); left =
        // Crossing (green, dashed 5 5: anything the loop touches).
        bool crossing = (_marqueeOverride ?? LassoModeFromTrail(_lassoPoints, _zoom)) == MarqueeMode.Crossing;
        _lassoPath.Stroke = new SolidColorBrush(crossing
            ? Color.FromArgb(0xCC, 0x00, 0xC8, 0x64) : Color.FromArgb(0xCC, 0x00, 0x64, 0xFF));
        _lassoPath.Fill = new SolidColorBrush(crossing
            ? Color.FromArgb(0x26, 0x00, 0xC8, 0x64) : Color.FromArgb(0x26, 0x00, 0x64, 0xFF));
        _lassoPath.StrokeDashArray = crossing ? new DoubleCollection { 5, 5 } : null;
        _lassoPath.Data = LassoGeometry(_lassoPoints);
        _lassoPath.Visibility = Visibility.Visible;
    }

    private void HideLasso()
    {
        if (_lassoPath is not null) _lassoPath.Visibility = Visibility.Collapsed;
    }

    /// <summary>The loop as a closed, filled figure.</summary>
    internal static Geometry LassoGeometry(IReadOnlyList<Point> points)
    {
        var geo = new StreamGeometry { FillRule = FillRule.Nonzero };
        if (points.Count < 2) return geo;
        using (StreamGeometryContext ctx = geo.Open())
        {
            ctx.BeginFigure(points[0], isFilled: true, isClosed: true);
            ctx.PolyLineTo(points.Skip(1).ToList(), isStroked: true, isSmoothJoin: false);
        }
        geo.Freeze();
        return geo;
    }

    /// <summary>
    /// Whether a mark lies wholly inside the loop. Uses the mark's own outline where it has one
    /// (so a diagonal line inside the loop counts even when its box pokes out), else its box.
    /// </summary>
    internal static bool LassoCatches(Geometry lasso, Rect bounds, Geometry? outline, bool crossing = false)
    {
        if (bounds.IsEmpty) return false;
        if (!lasso.Bounds.IntersectsWith(bounds)) return false;
        Geometry probe = outline ?? new RectangleGeometry(bounds);
        IntersectionDetail detail = lasso.FillContainsWithDetail(probe);
        return crossing
            ? detail is not (IntersectionDetail.Empty or IntersectionDetail.NotCalculated)
            : detail == IntersectionDetail.FullyContains;
    }

    /// <summary>
    /// Survey getLassoModeFromTrail (lassoSelection.js): the first point that has travelled
    /// 5 screen px sideways from the start decides. Right is Window, left is Crossing; a
    /// loop that never moves sideways stays Window.
    /// </summary>
    internal static MarqueeMode LassoModeFromTrail(IReadOnlyList<Point> points, double zoom)
    {
        if (points.Count < 2) return MarqueeMode.Window;
        double startX = points[0].X;
        for (int i = 1; i < points.Count; i++)
        {
            double dx = (points[i].X - startX) * zoom;
            if (Math.Abs(dx) < 5) continue;
            return dx >= 0 ? MarqueeMode.Window : MarqueeMode.Crossing;
        }
        return MarqueeMode.Window;
    }

    private List<UIElement> LassoHits(Point release)
    {
        var hits = new List<UIElement>();
        _lassoPoints.Add(release);
        if (_lassoPoints.Count < 3) return hits;
        Geometry lasso = LassoGeometry(_lassoPoints);
        bool crossing = (_marqueeOverride ?? LassoModeFromTrail(_lassoPoints, _zoom)) == MarqueeMode.Crossing;
        foreach (UIElement child in AnnotationCanvas.Children)
        {
            if (child is TextBox) continue;
            if (child is not FrameworkElement fe || fe.Tag is not AnnotationData) continue;
            if (LassoCatches(lasso, GetCanvasBounds(fe), CanvasGeometryOf(fe), crossing))
                hits.Add(fe);
        }
        _lassoPoints.Clear();
        return hits;
    }
}
