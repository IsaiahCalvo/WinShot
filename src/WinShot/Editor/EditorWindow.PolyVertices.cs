using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;

namespace WinShot.Editor;

public partial class EditorWindow
{
    private static readonly Brush PolyHandleRing = DraftBrush(0x4a, 0x90, 0xe2);
    private static readonly Geometry PolyPlusGlyph = Geometry.Parse("M 0,5 H 10 M 5,0 V 10").GetAsFrozen() as Geometry
        ?? throw new InvalidOperationException();
    private readonly List<(Grid Visual, Point Center, int Side)> _polyInsertHandles = new();
    private int _visiblePolyInsertHandles;
    private int _focusedPolyVertex = -1;
    private Point[]? _polyInsertDragStart;
    private Vector _polyDragGrabOffset;
    private double _polyVertexHitRadius;

    private int PolyCornerCount => (_selected as FrameworkElement)?.Tag is AnnotationData { Points: { } points }
        ? points.Length : 0;

    private static bool IsCurvedPoly(AnnotationData meta) => meta.Type == AnnotationData.TypePolyline
        && meta.PolylineCurved == true && AnnotationStyle.LineStyleFrom(meta) != LineBorderStyle.Cloud;

    private void LayoutPolyInsertHandles(AnnotationData meta, double[][] stored, Vector offset, Point pivot, double angle)
    {
        Point Corner(int i) => new(stored[i][0] + offset.X, stored[i][1] + offset.Y);
        int sides = meta.Type == AnnotationData.TypePolygon ? stored.Length : stored.Length - 1;
        double shortest = double.PositiveInfinity;
        for (int i = 0; i < stored.Length; i++)
        {
            double gap = (Corner(i) - Corner((i + 1) % stored.Length)).Length;
            if (gap > 0) shortest = Math.Min(shortest, gap);
        }
        double radius = HandleScreenPx / 2 * HandleScale;
        _polyVertexHitRadius = Math.Max(radius, Math.Min(16 * HandleScale, shortest / 2));
        if (_activeHandle >= 0) { HidePolyInsertHandles(); return; }

        Point[] corners = IsCurvedPoly(meta) ? Enumerable.Range(0, stored.Length).Select(Corner).ToArray() : [];
        int visible = 0;
        for (int side = 0; side < sides; side++)
        {
            Point a = Corner(side), b = Corner((side + 1) % stored.Length);
            if ((b - a).Length < 6 * radius) continue;
            Point center = corners.Length > 0
                ? PolylineSpline.PointAt(corners, side, 0.5, meta.PolylineCurveControls)
                : a + (b - a) / 2;
            if (angle != 0) center = AnnotationRotation.RotatePoint(center, pivot, angle);
            if (visible == _polyInsertHandles.Count)
            {
                var grid = new Grid { IsHitTestVisible = false };
                grid.Children.Add(new Ellipse { Fill = Brushes.White, Stroke = PolyHandleRing });
                grid.Children.Add(new Path
                {
                    Data = PolyPlusGlyph, Stroke = PolyHandleRing, Stretch = Stretch.Fill,
                    HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                });
                _polyInsertHandles.Add((grid, default, 0));
                HandleLayer.Children.Add(grid);
            }
            Grid visual = _polyInsertHandles[visible].Visual;
            visual.Width = visual.Height = radius * 1.5;
            ((Ellipse)visual.Children[0]).StrokeThickness = HandleScale;
            var plus = (Path)visual.Children[1];
            plus.Width = plus.Height = radius * 0.7;
            plus.StrokeThickness = HandleScale;
            Canvas.SetLeft(visual, center.X - visual.Width / 2);
            Canvas.SetTop(visual, center.Y - visual.Height / 2);
            visual.Visibility = Visibility.Visible;
            _polyInsertHandles[visible++] = (visual, center, side);
        }
        for (int i = visible; i < _visiblePolyInsertHandles; i++)
            _polyInsertHandles[i].Visual.Visibility = Visibility.Collapsed;
        _visiblePolyInsertHandles = visible;
    }

    private void HidePolyInsertHandles()
    {
        for (int i = 0; i < _visiblePolyInsertHandles; i++)
            _polyInsertHandles[i].Visual.Visibility = Visibility.Collapsed;
        _visiblePolyInsertHandles = 0;
    }

    private int HitTestPolyVertex(Point pos)
    {
        int count = PolyCornerCount;
        int nearest = -1;
        double best = double.PositiveInfinity;
        for (int i = 0; i < count; i++)
        {
            Rectangle thumb = _handleThumbs[i];
            var center = new Point(Canvas.GetLeft(thumb) + thumb.Width / 2, Canvas.GetTop(thumb) + thumb.Height / 2);
            double distance = (pos - center).LengthSquared;
            if (distance <= _polyVertexHitRadius * _polyVertexHitRadius && distance < best)
            {
                nearest = i;
                best = distance;
            }
        }
        double plusRadius = HandleScreenPx * HandleScale;
        for (int i = 0; i < _visiblePolyInsertHandles; i++)
        {
            var (_, center, side) = _polyInsertHandles[i];
            double distance = (pos - center).LengthSquared;
            if (distance <= plusRadius * plusRadius && distance < best)
            {
                nearest = count + side;
                best = distance;
            }
        }
        return nearest;
    }

    private bool TryGetEditablePoly(out Path poly, out AnnotationData meta)
    {
        if (_handleKind == HandleKind.Vertex && _selection.Count == 1
            && _selected is Path { Tag: AnnotationData { Locked: not true } data } path
            && data.Points is { Length: >= 2 })
        {
            poly = path;
            meta = data;
            return true;
        }
        poly = null!;
        meta = null!;
        return false;
    }

    private bool BeginPolyHandle(int handle, Point position, bool remove)
    {
        if (!TryGetEditablePoly(out Path poly, out AnnotationData meta)) return false;
        int count = PolyCornerCount;
        if (handle < count && remove)
        {
            RemovePolyCorner(poly, meta, handle);
            return true;
        }

        int index = handle < count ? handle : handle - count + 1;
        BeginResize(index, position);
        if (_resizeBefore?.Points is not { } points) return true;
        Point grab = AnnotationRotation.RotatePoint(position, RotationCentre(poly), -_resizeAngle);
        _focusedPolyVertex = index;
        if (handle >= count)
        {
            _polyInsertDragStart = InsertPolyPoint(meta, points, index - 1, 0.5, out var controls);
            meta.PolylineCurveControls = controls;
            meta.CloudFit = null;
            SetPolyPointsAtSameRotation(poly, meta, _polyInsertDragStart, _resizeAngle, RotationCentre(poly));
            _polyDragGrabOffset = _polyInsertDragStart[index] - grab;
        }
        else
            _polyDragGrabOffset = points[index] - grab;
        UpdateSelectionVisual();
        return true;
    }

    private void ClearPolyDrag()
    {
        _polyInsertDragStart = null;
        _polyDragGrabOffset = default;
    }

    private static Point[] InsertPolyPoint(AnnotationData meta, Point[] points, int side, double fraction,
        out PolylineControls[]? controls)
    {
        Point from = points[side], to = points[(side + 1) % points.Length];
        Point corner = from + (to - from) * fraction;
        controls = IsCurvedPoly(meta) ? PolylineSpline.Split(points, meta.PolylineCurveControls, side, fraction, out corner) : null;
        var result = new Point[points.Length + 1];
        Array.Copy(points, result, side + 1);
        result[side + 1] = corner;
        Array.Copy(points, side + 1, result, side + 2, points.Length - side - 1);
        return result;
    }

    private void SetPolyPointsAtSameRotation(Path poly, AnnotationData meta, Point[] points, double angle, Point originalPivot)
    {
        poly.RenderTransform = null;
        RebuildPolyGeometry(poly, meta, points);
        if (angle == 0) return;
        poly.UpdateLayout();
        Vector delta = RotationCentre(poly) - originalPivot;
        Vector shift = AnnotationRotation.RotatePoint(new Point(delta.X, delta.Y), default, angle)
            - new Point(delta.X, delta.Y);
        if (shift != default)
            RebuildPolyGeometry(poly, meta, points.Select(p => p + shift).ToArray());
        poly.UpdateLayout();
        AnnotationTransform.SetAngle(poly, angle);
    }

    private void CommitPolyPointChange(Path poly, AnnotationData meta, ResizeSnapshot before, Point[] points, int focus,
        PolylineControls[]? controls = null)
    {
        meta.CloudFit = null;
        meta.PolylineCurveControls = controls;
        SetPolyPointsAtSameRotation(poly, meta, points, before.Angle, RotationCentre(poly));
        _focusedPolyVertex = focus;
        var after = CaptureResizeSnapshot(poly, meta);
        void Restore(ResizeSnapshot snapshot)
        {
            ApplyResizeSnapshot(poly, snapshot);
            if (!ReferenceEquals(_selected, poly)) return;
            _focusedPolyVertex = -1;
            UpdateSelectionVisual();
        }
        Push(new EditorAction(undo: () => Restore(before), redo: () => Restore(after)), apply: false);
        UpdateSelectionVisual();
    }

    private void RemovePolyCorner(Path poly, AnnotationData meta, int index)
    {
        if (index < 0 || index >= PolyCornerCount) return;
        var before = CaptureResizeSnapshot(poly, meta);
        Point[] points = before.Points!;
        int minimum = meta.Type == AnnotationData.TypePolygon ? 3 : 2;
        if (points.Length > minimum)
            CommitPolyPointChange(poly, meta, before, points.Where((_, i) => i != index).ToArray(), -1,
                PolylineSpline.WithoutCorner(meta.PolylineCurveControls, points.Length, index));
        else
        {
            _focusedPolyVertex = -1;
            UpdateSelectionVisual();
        }
    }

    private bool DeleteFocusedPolyCorner()
    {
        if (_focusedPolyVertex < 0 || _activeHandle >= 0 || !TryGetEditablePoly(out Path poly, out AnnotationData meta))
            return false;
        RemovePolyCorner(poly, meta, _focusedPolyVertex);
        return true;
    }

    private (int Side, double Fraction)? HitPolyEdge(Path poly, AnnotationData meta, Point pos)
    {
        var points = CaptureResizeSnapshot(poly, meta).Points!;
        double angle = AnnotationTransform.AngleOf(poly);
        if (angle != 0) pos = AnnotationRotation.RotatePoint(pos, RotationCentre(poly), -angle);
        bool closed = meta.Type == AnnotationData.TypePolygon;
        bool curved = IsCurvedPoly(meta);
        IReadOnlyList<Point> edge = curved ? PolylineSpline.Sample(points, meta.PolylineCurveControls) : points;
        var hit = PolylineSpline.NearestEdge(edge, pos, _polyVertexHitRadius, closed);
        if (hit is not (int side, double fraction)) return null;
        if (curved)
        {
            fraction = (side % PolylineSpline.StepsPerSpan + fraction) / PolylineSpline.StepsPerSpan;
            side /= PolylineSpline.StepsPerSpan;
        }
        return fraction > 1e-6 && fraction < 1 - 1e-6 ? (side, fraction) : null;
    }

    private bool InsertPolyCornerAtEdge(Point pos)
    {
        if (!TryGetEditablePoly(out Path poly, out AnnotationData meta)
            || HitPolyEdge(poly, meta, pos) is not (int side, double fraction))
            return false;
        InsertPolyCorner(poly, meta, side, fraction);
        return true;
    }

    private void InsertPolyCorner(Path poly, AnnotationData meta, int side, double fraction)
    {
        var before = CaptureResizeSnapshot(poly, meta);
        var points = InsertPolyPoint(meta, before.Points!, side, fraction, out var controls);
        CommitPolyPointChange(poly, meta, before, points, side + 1, controls);
    }

    private static PolylineControls[]? ScalePolyCurve(PolylineControls[]? controls, double sx, double sy)
        => controls?.Select(c => new PolylineControls(c.OutX * sx, c.OutY * sy, c.InX * sx, c.InY * sy)).ToArray();

    private bool OpenPolyPointMenu(Point pos)
    {
        if (!TryGetEditablePoly(out Path poly, out AnnotationData meta)) return false;
        int hit = HitTestPolyVertex(pos);
        bool corner = hit >= 0 && hit < PolyCornerCount;
        var edge = corner ? null : HitPolyEdge(poly, meta, pos);
        if (!corner && edge is null) return false;
        if (corner) { _focusedPolyVertex = hit; UpdateSelectionVisual(); }
        var menu = new ContextMenu
        {
            Style = (Style)FindResource("DarkContextMenu"),
            PlacementTarget = Viewport,
            Placement = PlacementMode.MousePoint,
        };
        var item = new MenuItem
        {
            Header = corner ? "Delete point" : "Add point here",
            Style = (Style)FindResource("DarkMenuItem"),
            IsEnabled = !corner || PolyCornerCount > (meta.Type == AnnotationData.TypePolygon ? 3 : 2),
        };
        item.Click += (_, _) =>
        {
            if (!TryGetEditablePoly(out Path current, out AnnotationData data)
                || !ReferenceEquals(current, poly) || !ReferenceEquals(data, meta)) return;
            if (corner) RemovePolyCorner(poly, data, hit);
            else if (edge is (int side, double fraction)) InsertPolyCorner(poly, data, side, fraction);
        };
        menu.Items.Add(item);
        menu.IsOpen = true;
        return true;
    }
}
