using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using WinShot.Core;

namespace WinShot.Editor;

/// <summary>
/// Resizing several selected marks at once - Survey's group resize (utils/groupResize.js,
/// useSVGInteraction.js 'group-resize'), which follows Drawboard PDF's rules:
/// <list type="bullet">
/// <item>The frame scales about the grabber opposite the one dragged, or about its centre
/// with Alt. Shift keeps its proportions, following the bigger move.</item>
/// <item>A photo, text dragged by anything but a side, a mark turned off a right angle, or
/// a line turned 90 / 270 keeps the proportions too, as if Shift were held.</item>
/// <item>A group never flips, and no member gets thinner than 4 units (or its own size).</item>
/// <item>A mark turned 90 / 270 takes the two scales swapped.</item>
/// <item>Text scales its font from a corner, the top or the bottom; from a side only the
/// box width changes and the words rewrap. Line widths never change.</item>
/// </list>
/// </summary>
public partial class EditorWindow
{
    /// <summary>Survey MIN_RESIZE_PAGE_UNITS (resizeMinimum.js).</summary>
    private const double MinResizePageUnits = 4;

    /// <summary>Survey MIN_GROUP_SCALE: a zero scale would make ink's matrix singular.</summary>
    private const double MinGroupScale = 1e-6;

    /// <summary>Survey's frame padding around the union (SVGSelectionOverlay, 2 units).</summary>
    private const double GroupFramePadding = 2;

    private sealed class GroupMember
    {
        public required FrameworkElement Element { get; init; }
        public required AnnotationData Meta { get; init; }
        public required ResizeSnapshot Before { get; init; }
        /// <summary>The unrotated canvas box; the mark turns about its centre.</summary>
        public Rect Box { get; init; }
        public double Angle { get; init; }
        /// <summary>A callout's layout in canvas space (its move offset folded in).</summary>
        public CalloutLayout? Callout { get; init; }
        public Vector Offset { get; init; }
        public double FontSize { get; init; }
        /// <summary>The line look at the press, for marks whose width K may scale; null otherwise.</summary>
        public StyleSnapshot? Style { get; init; }
        /// <summary>True while the mark shows a K-scaled width.</summary>
        public bool WidthScaled { get; set; }
    }

    private List<GroupMember>? _groupResize;
    /// <summary>Survey groupResizeLineKeyRef: K is held during this group resize.</summary>
    private bool _groupLineKey;

    // Group rotate (Survey 'group-rotate', useSVGInteraction.js:2754-2850): every member's
    // centre orbits the union centre and its own angle takes the same turn, so the group
    // turns as one rigid frame. The tilted frame and frozen pivot persist across repeated
    // rotations and group resizes until the selection changes.
    private bool _groupRotating;
    private Point _groupPivot;
    private double _groupStartBearing;
    private double _groupStartAngle;
    private Rect _groupRotateBox;
    private double _groupFrameAngle;
    private Rect? _groupBaseBox;
    private Point? _groupFramePivot;
    private Rect? _groupResizeBaseBoxStart;
    private Point? _groupResizePivotStart;
    private double _groupResizeAngleStart;
    private Rect _groupFrame;            // the padded union the grabbers sit on, at press
    private Vector _groupGrabOffset;     // press-time grab offset in the group's local frame
    private double _groupMinScaleX, _groupMinScaleY;
    private bool _groupForcesProportions;

    internal void ResetGroupFrame()
    {
        _groupFrameAngle = 0;
        _groupBaseBox = null;
        _groupFramePivot = null;
    }

    internal void OffsetGroupFrame(double dx, double dy)
    {
        if (_groupBaseBox is Rect b)
            _groupBaseBox = new Rect(b.X + dx, b.Y + dy, b.Width, b.Height);
        if (_groupFramePivot is Point p)
            _groupFramePivot = new Point(p.X + dx, p.Y + dy);
    }

    /// <summary>Survey canGroupResizeMember plus WinShot's own marks that have no box resize.</summary>
    private static bool CanGroupResizeType(string? type) => type is
        AnnotationData.TypeRectangle or AnnotationData.TypeEllipse or AnnotationData.TypeImage
        or AnnotationData.TypeText or AnnotationData.TypeFreehand or AnnotationData.TypeHighlighter
        or AnnotationData.TypeStep or AnnotationData.TypeLine or AnnotationData.TypeArrow
        or AnnotationData.TypeCurvedArrow or AnnotationData.TypePolygon or AnnotationData.TypePolyline
        or AnnotationData.TypeCallout;

    /// <summary>
    /// Survey groupCanResize (SVGAnnotationLayer.jsx:9615-9625): the frame shows its eight
    /// grabbers when every member can take a resize; a locked member keeps it move-only.
    /// </summary>
    private bool GroupCanResize()
    {
        if (_selection.Count < 2) return false;
        foreach (UIElement el in _selection)
        {
            if (el is not FrameworkElement { Tag: AnnotationData meta }) return false;
            if (meta.Locked == true || !CanGroupResizeType(meta.Type)) return false;
        }
        return true;
    }

    private static bool IsSideways(double angle)
    {
        double a = ((angle % 180) + 180) % 180;
        return Math.Abs(a - 90) < 0.01;
    }

    private static bool IsRightAngle(double angle)
    {
        double a = ((angle % 90) + 90) % 90;
        return a < 0.01 || 90 - a < 0.01;
    }

    private static bool HandleAffectsX(int handle) => handle is not (4 or 6);
    private static bool HandleAffectsY(int handle) => handle is not (5 or 7);

    /// <summary>Survey textScalesFontFor: every grabber but the left / right side.</summary>
    private static bool TextScalesFontFor(int handle) => handle is not (5 or 7);

    /// <summary>Survey markNeedsUniformGroupScale.</summary>
    private static bool MemberNeedsUniformScale(AnnotationData meta, double angle, int handle)
    {
        if (!IsRightAngle(angle)) return true;
        if (meta.Type is AnnotationData.TypeLine or AnnotationData.TypeArrow or AnnotationData.TypeCurvedArrow
            && IsSideways(angle)) return true;
        if (meta.Type == AnnotationData.TypeImage) return true;
        if (meta.Type == AnnotationData.TypeText && TextScalesFontFor(handle)) return true;
        return false;
    }

    /// <summary>Survey memberAxisScale: a mark turned 90 / 270 reads the frame's scales swapped.</summary>
    private static (double X, double Y) MemberAxisScale(double angle, double sx, double sy) =>
        IsSideways(angle) ? (sy, sx) : (sx, sy);

    /// <summary>Survey scaledTextBoxLength: only the length inside the fixed padding scales.</summary>
    private static double ScaledTextBoxLength(double length, double k, double padding) =>
        Math.Max(2 * padding, (Math.Abs(length) - 2 * padding) * k + 2 * padding);

    /// <summary>Survey resolveGroupResizeScale.</summary>
    internal static (double Sx, double Sy) ResolveGroupResizeScale(int handle, double sx, double sy,
        bool keepProportions, double minScaleX, double minScaleY)
    {
        bool affectsX = HandleAffectsX(handle), affectsY = HandleAffectsY(handle);
        double x = affectsX && double.IsFinite(sx) ? sx : 1;
        double y = affectsY && double.IsFinite(sy) ? sy : 1;
        // A group never mirrors: past the fixed side it stops at its minimum.
        x = Math.Max(x, 0);
        y = Math.Max(y, 0);
        if (keepProportions)
        {
            if (handle < 4)
            {
                // lockAspectToBiggerMove: follow whichever axis moved further from 1.
                double k = Math.Abs(x - 1) >= Math.Abs(y - 1) ? x : y;
                x = y = k;
            }
            else if (affectsX) y = x;
            else x = y;
        }
        minScaleX = Math.Max(minScaleX, MinGroupScale);
        minScaleY = Math.Max(minScaleY, MinGroupScale);
        if (keepProportions)
        {
            double k = Math.Max(x, Math.Max(minScaleX, minScaleY));
            return (k, k);
        }
        return (affectsX ? Math.Max(x, minScaleX) : 1, affectsY ? Math.Max(y, minScaleY) : 1);
    }

    /// <summary>Survey groupResizeMinimumScale.</summary>
    private static (double X, double Y) GroupMinimumScale(IEnumerable<Rect> boxes)
    {
        double mx = 0, my = 0;
        foreach (Rect b in boxes)
        {
            double w = Math.Abs(b.Width), h = Math.Abs(b.Height);
            if (w > 0) mx = Math.Max(mx, Math.Min(MinResizePageUnits, w) / w);
            if (h > 0) my = Math.Max(my, Math.Min(MinResizePageUnits, h) / h);
        }
        return (mx, my);
    }

    /// <summary>The union of the selection's drawn (turned) boxes, unpadded.</summary>
    private Rect SelectionUnion()
    {
        Rect union = Rect.Empty;
        foreach (UIElement el in _selection)
        {
            if (!AnnotationCanvas.Children.Contains(el)) continue;
            Rect b = GetCanvasBounds(el);
            union = union.IsEmpty ? b : Rect.Union(union, b);
        }
        return union;
    }

    private (Rect Box, double Angle, Point Pivot) GroupFrameFor(Rect union)
    {
        if (_groupRotating)
            return (_groupRotateBox, _groupFrameAngle, _groupPivot);

        var center = new Point(union.Left + union.Width / 2, union.Top + union.Height / 2);
        if (_groupBaseBox is { } box && Math.Abs(_groupFrameAngle) >= 0.01)
            return (box, _groupFrameAngle,
                _groupFramePivot ?? new Point(box.Left + box.Width / 2, box.Top + box.Height / 2));
        return (union, 0, center);
    }

    /// <summary>The frame's eight resize handles and its rotate grip.</summary>
    private void LayoutGroupHandles(Rect union)
    {
        var (box, angle, pivot) = GroupFrameFor(union);
        LayoutBoxHandles(box, angle, GroupFramePadding, rotationCentre: pivot);
        if (_selection.OfType<CalloutAnnotation>().Any()) HideRotateThumb();
    }

    private void BeginGroupResize(int handle, Point pos)
    {
        var members = new List<GroupMember>();
        foreach (UIElement el in _selection)
        {
            if (el is not FrameworkElement { Tag: AnnotationData meta } fe) continue;
            if (!AnnotationCanvas.Children.Contains(fe)) continue;
            double angle = meta.Type == AnnotationData.TypeStep ? 0 : AnnotationTransform.AngleOf(fe);
            Vector off = ElementOffset(fe);
            CalloutLayout? callout = null;
            if (fe is CalloutAnnotation c)
            {
                var l = c.Layout;
                callout = CalloutLayout.Raw(l.Tip + off, l.Knee + off,
                    new Rect(l.Box.X + off.X, l.Box.Y + off.Y, l.Box.Width, l.Box.Height), l.Descender);
            }
            members.Add(new GroupMember
            {
                Element = fe,
                Meta = meta,
                Before = CaptureResizeSnapshot(fe, meta),
                Box = UnrotatedCanvasBounds(fe),
                Angle = angle,
                Callout = callout,
                Offset = off,
                FontSize = CurrentFontSize(fe) ?? meta.FontSize ?? CalloutLayout.DefaultFontSize,
                // A pen or highlighter stroke is left out, as Survey leaves out a 'path'.
                Style = meta.Type is not (AnnotationData.TypeFreehand or AnnotationData.TypeHighlighter)
                    && CanRestyle(fe, null, 1, null) && (meta.Thickness ?? 0) > 0
                    ? SnapshotStyle(fe, meta.Clone()) : null,
            });
        }
        if (members.Count < 2) return;
        _groupResize = members;
        _groupResizeAngleStart = _groupFrameAngle;
        _groupResizeBaseBoxStart = _groupBaseBox;
        _groupResizePivotStart = _groupFramePivot;
        Rect union = SelectionUnion();
        if (handle == RotateHandleIndex)
        {
            _groupRotating = true;
            Rect baseBox = _groupBaseBox ?? union;
            Point pivot = _groupFramePivot ?? new Point(baseBox.Left + baseBox.Width / 2, baseBox.Top + baseBox.Height / 2);
            _groupRotateBox = baseBox;
            _groupBaseBox = baseBox;
            _groupPivot = pivot;
            _groupFramePivot = pivot;
            _groupStartAngle = _groupFrameAngle;
            _groupStartBearing = AnnotationRotation.AngleFromPointer(_groupPivot, pos);
            return;
        }

        Rect frameBase = (_groupBaseBox is Rect existing && Math.Abs(_groupFrameAngle) >= 0.01) ? existing : union;
        Point framePivot = _groupFramePivot ?? new Point(frameBase.Left + frameBase.Width / 2, frameBase.Top + frameBase.Height / 2);
        Rect padded = frameBase;
        padded.Inflate(GroupFramePadding, GroupFramePadding);
        _groupFrame = padded;
        Point pressLocal = Math.Abs(_groupFrameAngle) >= 0.01
            ? AnnotationRotation.RotatePoint(pos, framePivot, -_groupFrameAngle)
            : pos;
        _groupGrabOffset = handle is >= 0 and < 8
            ? BoxHandlePoints(_groupFrame)[handle] - pressLocal
            : default;

        (_groupMinScaleX, _groupMinScaleY) = GroupMinimumScale(members.Select(m => m.Box));
        _groupForcesProportions = Math.Abs(_groupFrameAngle) >= 0.01
            || members.Any(m => MemberNeedsUniformScale(m.Meta, m.Angle, handle));

        // Survey snaps the dragged edge to the other marks' edges (canvas audit chunk 2).
        _snapOthers = new List<Rect> { new(0, 0, AnnotationCanvas.ActualWidth, AnnotationCanvas.ActualHeight) };
        foreach (UIElement child in AnnotationCanvas.Children)
        {
            if (_selection.Contains(child) || child is not FrameworkElement { Tag: AnnotationData } other) continue;
            if (other.Visibility != Visibility.Visible) continue;
            Rect b = GetCanvasBounds(child);
            if (!b.IsEmpty) _snapOthers.Add(b);
        }
    }

    private void DragGroupRotate(Point pos)
    {
        if (_groupResize is not { } members) return;
        if (!_rotateTravelled)
        {
            if ((pos - _rotatePressAt).Length * _zoom <= RotateDragThresholdPx) return;
            _rotateTravelled = true;
        }
        // Survey: the group's turn from where the drag began pulls to quarter turns within
        // 4 degrees; Shift = hard 15 degree steps; Alt = free - the same feel as one mark.
        double raw = AnnotationRotation.AngleFromPointer(_groupPivot, pos) - _groupStartBearing;
        double delta = AnnotationRotation.ResolveDrag(raw, ShapeConstraint.ShiftHeld,
            free: (Keyboard.Modifiers & ModifierKeys.Alt) != 0);
        _groupFrameAngle = AnnotationRotation.Normalize(_groupStartAngle + delta);
        foreach (var m in members)
        {
            FrameworkElement fe = m.Element;
            Point c = new(m.Box.Left + m.Box.Width / 2, m.Box.Top + m.Box.Height / 2);
            Vector shift = AnnotationRotation.RotatePoint(c, _groupPivot, delta) - c;
            if (m.Meta.Type == AnnotationData.TypeStep && fe is Grid badge)
            {
                // A counter's nub turns with the group; the badge itself stays upright.
                double pointer = AnnotationRotation.Normalize(m.Before.Angle + delta);
                AnnotationFactory.SetStepPointerAngle(badge, pointer);
                m.Meta.PointerAngle = pointer;
                AnnotationTransform.SetOffset(fe, m.Offset + shift);
                continue;
            }
            double angle = AnnotationRotation.Normalize(m.Angle + delta);
            // Rotate first about the element's own centre, then the move offset - the same
            // order a single-mark turn uses, so the centre lands exactly on its orbit.
            AnnotationTransform.Apply(fe, m.Offset + shift, angle, AnnotationTransform.LocalCentre(fe));
            m.Meta.Angle = angle;
        }
        UpdateSelectionVisual();
    }

    private void DragGroupResize(Point pos)
    {
        if (_groupResize is not { } members) return;
        if (_groupRotating) { DragGroupRotate(pos); return; }
        Rect u = _groupFrame;
        int handle = _activeHandle;
        bool tilted = Math.Abs(_groupFrameAngle) >= 0.01;
        Point framePivot = _groupResizePivotStart ?? new Point(u.Left + u.Width / 2, u.Top + u.Height / 2);
        Point localPos = (tilted ? AnnotationRotation.RotatePoint(pos, framePivot, -_groupFrameAngle) : pos) + _groupGrabOffset;

        bool fromCentre = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;
        Point centre = new(u.Left + u.Width / 2, u.Top + u.Height / 2);
        Point anchor = fromCentre ? centre : ShapeConstraint.AnchorPoint(u, handle);
        Point grip = BoxHandlePoints(u)[handle];
        double origDx = grip.X - anchor.X; if (origDx == 0) origDx = 1;
        double origDy = grip.Y - anchor.Y; if (origDy == 0) origDy = 1;
        bool keep = ShapeConstraint.ShiftHeld || _groupForcesProportions;
        double liveDx = localPos.X - anchor.X, liveDy = localPos.Y - anchor.Y;

        if (!tilted && SnappingOn && !keep && !fromCentre && _snapOthers is { } others)
        {
            double tol = MoveSnapScreenPx / Math.Max(0.01, _zoom);
            if (HandleAffectsX(handle)) liveDx += ObjectSnap.EdgeOffset(anchor.X + liveDx, others, axisX: true, tol);
            if (HandleAffectsY(handle)) liveDy += ObjectSnap.EdgeOffset(anchor.Y + liveDy, others, axisX: false, tol);
        }

        var (sx, sy) = ResolveGroupResizeScale(handle, liveDx / origDx, liveDy / origDy, keep,
            _groupMinScaleX, _groupMinScaleY);
        Point worldAnchor = tilted ? AnnotationRotation.RotatePoint(anchor, framePivot, _groupFrameAngle) : anchor;
        Point Scale(Point p)
        {
            if (!tilted)
                return new Point(anchor.X + (p.X - anchor.X) * sx, anchor.Y + (p.Y - anchor.Y) * sy);
            Point localP = AnnotationRotation.RotatePoint(p, framePivot, -_groupFrameAngle);
            Point scaledLocal = new(anchor.X + (localP.X - anchor.X) * sx, anchor.Y + (localP.Y - anchor.Y) * sy);
            Vector fromAnchor = scaledLocal - anchor;
            Point rotatedOffset = AnnotationRotation.RotatePoint(new Point(fromAnchor.X, fromAnchor.Y), new Point(0, 0), _groupFrameAngle);
            return new Point(worldAnchor.X + rotatedOffset.X, worldAnchor.Y + rotatedOffset.Y);
        }

        if (tilted && _groupResizeBaseBoxStart is Rect startBase)
        {
            Point c0 = new(startBase.Left + startBase.Width / 2, startBase.Top + startBase.Height / 2);
            Point scaledCenterLocal = new(anchor.X + (c0.X - anchor.X) * sx, anchor.Y + (c0.Y - anchor.Y) * sy);
            Vector dCenter = scaledCenterLocal - anchor;
            Point rotatedCenter = AnnotationRotation.RotatePoint(new Point(dCenter.X, dCenter.Y), new Point(0, 0), _groupFrameAngle);
            Point newWorldCenter = new(worldAnchor.X + rotatedCenter.X, worldAnchor.Y + rotatedCenter.Y);
            double newW = Math.Max(1, startBase.Width * sx);
            double newH = Math.Max(1, startBase.Height * sy);
            _groupBaseBox = new Rect(newWorldCenter.X - newW / 2, newWorldCenter.Y - newH / 2, newW, newH);
            _groupFramePivot = newWorldCenter;
        }

        int savedHandle = _activeHandle;
        var savedBefore = _resizeBefore;
        double savedAngle = _resizeAngle;
        try
        {
            foreach (var m in members)
            {
                m.Element.Tag = m.Meta;
                ApplyGroupMember(m, handle, sx, sy, Scale);
                ApplyGroupLineWidth(m, sx, sy);
            }
        }
        finally
        {
            _activeHandle = savedHandle;
            _resizeBefore = savedBefore;
            _resizeAngle = savedAngle;
        }
        UpdateSelectionVisual();
        ShowSnapGuides();
    }

    /// <summary>
    /// Survey scaledGroupLineWidth: with K held the line width takes the smaller of the two
    /// scales (rounded to 0.01, at least 0.1); without it the width stays as it was.
    /// </summary>
    internal static double ScaledGroupLineWidth(double width, double sx, double sy)
    {
        double k = Math.Min(Math.Abs(sx), Math.Abs(sy));
        if (!(width > 0) || !double.IsFinite(k) || k <= 0) return width;
        return Math.Max(0.1, Math.Round(width * k * 100) / 100);
    }

    private void ApplyGroupLineWidth(GroupMember m, double sx, double sy)
    {
        if (m.Style is not { } style) return;
        if (_groupLineKey)
        {
            ApplyGroupWidth(m.Element, ScaledGroupLineWidth(style.Thickness, sx, sy));
            m.WidthScaled = true;
        }
        else if (m.WidthScaled)
        {
            ApplyGroupWidth(m.Element, style.Thickness);
            m.WidthScaled = false;
        }
    }

    private void ApplyGroupWidth(FrameworkElement element, double width)
    {
        if (element.Tag is AnnotationData meta)
            ApplyStyleSnapshot(element, SnapshotStyle(element, meta).With(null, width, null));
    }

    private void ApplyGroupMember(GroupMember m, int handle, double sx, double sy, Func<Point, Point> scale)
    {
        FrameworkElement fe = m.Element;
        AnnotationData meta = m.Meta;
        Rect box = m.Box;
        var (ax, ay) = MemberAxisScale(m.Angle, sx, sy);
        Point c = new(box.Left + box.Width / 2, box.Top + box.Height / 2);
        Point nc = scale(c);

        if (m.Callout is CalloutLayout cl)
        {
            ApplyGroupCallout((CalloutAnnotation)fe, m, cl, handle, sx, sy, scale);
            return;
        }

        if (meta.Type == AnnotationData.TypeStep)
        {
            // Survey: a counter's centre moves with the frame and its radius takes the
            // average of the two scales, so the bubble stays round; the nub keeps its bearing.
            double r0 = m.Before.Bounds.Width / (2 * CounterGeometry.TipDistance(1));
            double r = r0 * Math.Max(0.05, (sx + sy) / 2);
            _resizeBefore = m.Before;
            _resizeAngle = 0;
            ResizeCounter(fe, meta, new Rect(nc.X - r, nc.Y - 1.5 * r, 2 * r, 2.5 * r));
            return;
        }

        if (meta.Type == AnnotationData.TypeText)
        {
            bool scalesFont = TextScalesFontFor(handle);
            double k = Math.Min(ax, ay);
            if (fe is Grid || meta.Rect is { Length: >= 4 })
            {
                double pad = AnnotationFactory.TextPadding;
                double w = scalesFont ? ScaledTextBoxLength(box.Width, ax, pad) : box.Width * ax;
                double h = scalesFont ? ScaledTextBoxLength(box.Height, ay, pad) : box.Height;
                if (scalesFont) SetFontSize(fe, Math.Round(Math.Max(1, m.FontSize * k) * 10) / 10);
                _resizeBefore = m.Before;
                ResizeTextElement(fe, meta, new Rect(nc.X - w / 2, nc.Y - h / 2, w, h));
                if (!scalesFont && fe is Grid g && g.Children.OfType<TextBlock>().FirstOrDefault() is TextBlock tb)
                {
                    // Drawboard: words rewrapped by a side drag grow the box downward so no
                    // line is cut off (textBoxFit.js) - the top stays put.
                    tb.Measure(new Size(Math.Max(1, w - 2 * pad), double.PositiveInfinity));
                    double need = tb.DesiredSize.Height + 2 * pad;
                    if (need > h)
                    {
                        fe.Height = need;
                        meta.Rect = new[] { nc.X - w / 2, nc.Y - h / 2, w, need };
                    }
                }
            }
            else
            {
                // A label without a box: the font scales and the label re-centres.
                if (scalesFont) SetFontSize(fe, m.FontSize * k);
                FlattenTransformIntoCanvas(fe);
                fe.UpdateLayout();
                Rect now = UnrotatedCanvasBounds(fe);
                Canvas.SetLeft(fe, Canvas.GetLeft(fe) + nc.X - (now.Left + now.Width / 2));
                Canvas.SetTop(fe, Canvas.GetTop(fe) + nc.Y - (now.Top + now.Height / 2));
            }
            RestoreGroupAngle(fe, meta, m.Angle);
            return;
        }

        double nw = box.Width * ax, nh = box.Height * ay;
        var next = new Rect(nc.X - nw / 2, nc.Y - nh / 2, nw, nh);
        _resizeBefore = m.Before;
        _resizeAngle = m.Angle;
        // Handle 2 (bottom-right) with the pointer placed past the box's own top-left by the
        // new size: the per-type resizers then scale about that corner and never mirror, and
        // ResizeInk's shift lands the stroke on `next`.
        _activeHandle = 2;
        Point local = new(m.Before.Bounds.Left + nw, m.Before.Bounds.Top + nh);
        ApplyBoxResize(fe, meta, next, local);
        RestoreGroupAngle(fe, meta, m.Angle);
    }

    private static void RestoreGroupAngle(FrameworkElement fe, AnnotationData meta, double angle)
    {
        if (Math.Abs(angle) < 0.01) return;
        fe.UpdateLayout();
        AnnotationTransform.SetAngle(fe, angle);
        meta.Angle = angle;
    }

    /// <summary>
    /// Survey scaleCalloutForGroup: the tip and the bend move with the frame; the text box
    /// acts like a text mark - from a corner, the top or the bottom its font scales (the box
    /// inside its fixed padding); from a side only the width changes and the words rewrap.
    /// </summary>
    private void ApplyGroupCallout(CalloutAnnotation callout, GroupMember m, CalloutLayout cl, int handle,
        double sx, double sy, Func<Point, Point> scale)
    {
        Point tip = scale(cl.Tip) - m.Offset;
        Point knee = scale(cl.Knee) - m.Offset;
        Rect b = cl.Box;
        Point centre = scale(new Point(b.Left + b.Width / 2, b.Top + b.Height / 2)) - m.Offset;
        bool scalesFont = TextScalesFontFor(handle);
        double pad = CalloutLayout.TextPadding;
        double w = scalesFont ? ScaledTextBoxLength(b.Width, sx, pad) : b.Width * sx;
        double h = b.Height * sy;
        var meta = m.Before.Meta.Clone();
        if (scalesFont)
            meta.FontSize = Math.Round(Math.Max(1, m.FontSize * Math.Min(sx, sy)) * 10) / 10;
        var layout = CalloutLayout.Raw(tip, knee, new Rect(centre.X - w / 2, centre.Y - h / 2, w, h),
            CalloutDescender(meta));
        ApplyCalloutMeta(callout, layout, meta, callout.Text);
        callout.Tag = CalloutDataFrom(callout.Layout, meta);
    }

    private void EndGroupResize()
    {
        var members = _groupResize;
        _groupResize = null;
        _groupRotating = false;
        _resizeBefore = null;
        _snapOthers = null;
        HideSnapGuides();
        if (members is null) return;
        _groupLineKey = false;
        var changes = new List<(UIElement El, ResizeSnapshot Before, ResizeSnapshot After)>();
        var widths = new List<(FrameworkElement El, double Before, double After)>();
        foreach (var m in members)
        {
            if (m.Element.Tag is not AnnotationData meta) continue;
            var after = CaptureResizeSnapshot(m.Element, meta);
            if (!after.NearlyEquals(m.Before)) changes.Add((m.Element, m.Before, after));
            if (m.WidthScaled && m.Style is { } style)
                widths.Add((m.Element, style.Thickness, SnapshotStyle(m.Element, meta).Thickness));
        }
        if (changes.Count == 0 && widths.Count == 0)
        {
            UpdateSelectionVisual();
            return;
        }
        double beforeAngle = _groupResizeAngleStart;
        Rect? beforeBaseBox = _groupResizeBaseBoxStart;
        Point? beforePivot = _groupResizePivotStart;
        double afterAngle = _groupFrameAngle;
        Rect? afterBaseBox = _groupBaseBox;
        Point? afterPivot = _groupFramePivot;
        _justDraggedAt = Environment.TickCount64;
        Push(new EditorAction(
            undo: () =>
            {
                foreach (var c in changes) ApplyResizeSnapshot(c.El, c.Before);
                foreach (var w in widths) ApplyGroupWidth(w.El, w.Before);
                _groupFrameAngle = beforeAngle;
                _groupBaseBox = beforeBaseBox;
                _groupFramePivot = beforePivot;
                UpdateSelectionVisual();
            },
            redo: () =>
            {
                foreach (var c in changes) ApplyResizeSnapshot(c.El, c.After);
                foreach (var w in widths) ApplyGroupWidth(w.El, w.After);
                _groupFrameAngle = afterAngle;
                _groupBaseBox = afterBaseBox;
                _groupFramePivot = afterPivot;
                UpdateSelectionVisual();
            }),
            apply: false);
        UpdateSelectionVisual();
    }

    private void AbortGroupResize()
    {
        var members = _groupResize;
        _groupResize = null;
        _groupRotating = false;
        _resizeBefore = null;
        _snapOthers = null;
        HideSnapGuides();
        _groupLineKey = false;
        _groupFrameAngle = _groupResizeAngleStart;
        _groupBaseBox = _groupResizeBaseBoxStart;
        _groupFramePivot = _groupResizePivotStart;
        if (members is null) return;
        foreach (var m in members)
        {
            ApplyResizeSnapshot(m.Element, m.Before);
            if (m.WidthScaled && m.Style is { } style) ApplyGroupWidth(m.Element, style.Thickness);
        }
    }
}
