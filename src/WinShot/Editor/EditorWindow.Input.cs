using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using Microsoft.Win32;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Editor;

public partial class EditorWindow : Window
{
    // ------------------------------------------------------------ mouse input

    /// <summary>
    /// In-process pointer seam. The WPF handlers below wrap the real event into this so a
    /// harness can drive every tool with plain points on the hidden test desktop — no real
    /// mouse, no visible window. GetPosition mirrors MouseEventArgs for the two elements
    /// the tools ask about (the canvas in content px, the viewport in screen px).
    /// </summary>
    internal sealed class PointerArgs
    {
        public PointerArgs(Point canvas, Point viewport, MouseButton button = MouseButton.Left,
            int clickCount = 1, object? source = null, IReadOnlyList<Point>? canvasSamples = null,
            TabletDeviceType? tabletDevice = null)
        {
            Canvas = canvas; Viewport = viewport; ChangedButton = button; ClickCount = clickCount; OriginalSource = source;
            CanvasSamples = canvasSamples is { Count: > 0 } ? canvasSamples : new[] { canvas };
            TabletDevice = tabletDevice;
        }
        public Point Canvas { get; }

        /// <summary>
        /// Every sub-frame sample this event carried, in canvas coordinates. Survey feeds its
        /// ink tools getCoalescedEvents() (SVGAnnotationLayer.jsx:733-741) so a 120-240Hz pen
        /// contributes all of its points; WPF's equivalent is the stylus packet buffer. A plain
        /// mouse move has no history API, so it contributes exactly one sample.
        /// </summary>
        public IReadOnlyList<Point> CanvasSamples { get; }
        public Point Viewport { get; }
        public MouseButton ChangedButton { get; }
        public int ClickCount { get; }
        public object? OriginalSource { get; }
        public TabletDeviceType? TabletDevice { get; }
        public bool Handled { get; set; }
        public Point GetPosition(IInputElement relativeTo) => relativeTo is Canvas ? Canvas : Viewport;
    }

    private PointerArgs Wrap(MouseEventArgs e, MouseButton button, int clickCount) =>
        new(e.GetPosition(AnnotationCanvas), e.GetPosition(Viewport), button, clickCount, e.OriginalSource,
            CoalescedSamples(e), e.StylusDevice?.TabletDevice.Type);

    /// <summary>Stylus/touch packets behind this move, if any - WPF's coalesced events.</summary>
    private IReadOnlyList<Point>? CoalescedSamples(MouseEventArgs e)
    {
        if (e.StylusDevice is null) return null;
        try
        {
            var packets = e.StylusDevice.GetStylusPoints(AnnotationCanvas);
            if (packets is null || packets.Count == 0) return null;
            var pts = new List<Point>(packets.Count);
            foreach (var sp in packets) pts.Add(sp.ToPoint());
            return pts;
        }
        catch (InvalidOperationException) { return null; }
    }

    private void OnViewportMouseDown(object sender, MouseButtonEventArgs e)
    {
        var p = Wrap(e, e.ChangedButton, e.ClickCount);
        PointerDown(p);
        if (p.Handled) e.Handled = true;
    }

    private void OnViewportMouseMove(object sender, MouseEventArgs e) => PointerMove(Wrap(e, MouseButton.Left, 1));

    private void OnViewportMouseUp(object sender, MouseButtonEventArgs e)
    {
        var p = Wrap(e, e.ChangedButton, 1);
        PointerUp(p);
        if (p.Handled) e.Handled = true;
    }

    internal void PointerDown(PointerArgs e)
    {
        QueueCanvasBoundsRefresh();
        if (_sourceOperationActive) return;
        if (IsRotationPillSource(e.OriginalSource)) return; // the pill is its own control
        if (IsQuickBarSource(e.OriginalSource)) return; // so is the selection quick bar
        CloseQuickBarLineCard(restoreFocus: false);
        if (IsTextBarSource(e.OriginalSource)) return;  // and Text select's Copy bar
        // Survey keeps the fit mode across annotation clicks; only an explicit zoom
        // (ZoomAt -> ViewFitMode.Free, Survey's MANUAL) stops the view tracking the viewport.
        bool panGesture = e.ChangedButton == MouseButton.Middle ||
            (e.ChangedButton == MouseButton.Left && (_spaceDown || _tool == EditorTool.Pan));
        if (panGesture)
        {
            if (!_panning && !_dragging && !_movingSelection)
            {
                StartPan(e.GetPosition(Viewport));
                e.Handled = true;
            }
            return;
        }
        if (e.ChangedButton != MouseButton.Left || _panning) return;

        // GetPosition against the content element inverts the view transform,
        // so every tool works in content (source-pixel) coordinates.
        var pos = e.GetPosition(AnnotationCanvas);

        // Text select picks the picture's own words, never a mark (EditorWindow.TextSelect.cs).
        if (_textSelectMode && _tool == EditorTool.Select)
        {
            TextSelectPointerDown(pos, e);
            return;
        }

        // A pending curved arrow eats this click: on its handle → start bending,
        // anywhere else → commit it (and fall through, e.g. to start a new curve).
        if (_pendingCurve is not null)
        {
            if ((pos - _curveControl).Length <= 9 / _zoom)
            {
                _draggingCurveHandle = true;
                Viewport.CaptureMouse();
                e.Handled = true;
                return;
            }
            CommitPendingCurve();
        }

        // Resize handles take priority over selection/draw so grabbing a thumb on a
        // selected annotation (or a pending crop rect) starts a resize rather than a move.
        if (_polyDraft is null && _handleKind != HandleKind.None)
        {
            int handle = HitTestHandle(pos);
            if (handle >= 0)
            {
                if (!BeginPolyHandle(handle, pos, e.TabletDevice is null && Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)))
                    BeginResize(handle, pos);
                e.Handled = true;
                return;
            }
        }
        if (_polyDraft is null && e.ClickCount == 2 && e.TabletDevice != TabletDeviceType.Touch && InsertPolyCornerAtEdge(pos))
        {
            e.Handled = true;
            return;
        }
        if (_focusedPolyVertex >= 0)
        {
            _focusedPolyVertex = -1;
            UpdateSelectionVisual();
        }

        // Polygon / polyline are CLICK-TO-PLACE, not drag-out, so they never reach
        // DrawMouseDown's press-drag-release machinery: every left click drops one vertex, and
        // the run is finished explicitly (EditorWindow.Poly.cs).
        if (PolyDraft.IsPolyTool(_tool))
        {
            CommitText();
            if (PolyPointerDown(pos, Keyboard.Modifiers.HasFlag(ModifierKeys.Shift), e.TabletDevice))
            {
                e.Handled = true;
                return;
            }
        }

        if (_tool == EditorTool.Select)
        {
            SelectMouseDown(pos, e);
            return;
        }
        DrawMouseDown(pos, e);
    }

    internal void PointerMove(PointerArgs e)
    {
        if (_sourceOperationActive) return;
        if (_dragging || _activeHandle >= 0 || _movingSelection || _movingCalloutBox ||
            _counterDrag is not null || _draggingCurveHandle || _polyDraft is not null)
            QueueCanvasBoundsRefresh();
        if (_counterDrag is not null)
        {
            ApplyCounterDragMove(e.GetPosition(AnnotationCanvas));
            return;
        }
        if (_panning)
        {
            var p = e.GetPosition(Viewport);
            ViewTranslate.X += p.X - _panLast.X;
            ViewTranslate.Y += p.Y - _panLast.Y;
            _panLast = p;
            ClampView();
            return;
        }
        // The rubber band tracks the cursor for as long as a draft is alive — no button held,
        // because a click-to-place draft is not a drag.
        if (_polyDraft is not null)
        {
            PolyPointerMove(e.GetPosition(AnnotationCanvas),
                Keyboard.Modifiers.HasFlag(ModifierKeys.Shift));
            return;
        }
        if (_textSelectMode && _tool == EditorTool.Select)
        {
            TextSelectPointerMove(e.GetPosition(AnnotationCanvas));
            return;
        }

        bool onHandle = false;
        if (_activeHandle < 0 && !_dragging && !_movingSelection && !_marqueeSelecting && _handleKind != HandleKind.None)
        {
            var hoverPos = e.GetPosition(AnnotationCanvas);
            UpdateRotationPillHover(hoverPos);
            // Survey paints a per-handle cursor (rotation-aware resize arrows, crosshair on
            // the rotation grip, grab on endpoints/tip). Restore the tool cursor on exit.
            onHandle = UpdateHandleCursor(hoverPos);
            if (!onHandle) UpdateCursor();
        }
        UpdateCalloutHover(e.GetPosition(AnnotationCanvas));
        UIElement? hoverHit = UpdateHoverHalo(e.GetPosition(AnnotationCanvas));
        // Survey gives every annotation its own cursor: 'move' once selected, 'pointer' while
        // merely hovered (SVGAnnotationLayer.jsx:3928). A handle underneath keeps its own
        // resize/grab cursor, and pan mode keeps the grab hand.
        if (!onHandle && _tool == EditorTool.Select && !_panning && !_spaceDown)
            SetSurfaceCursor(hoverHit is null
                ? Cursors.Arrow
                : ReferenceEquals(hoverHit, _selected) || _selection.Contains(hoverHit)
                    ? Cursors.SizeAll
                    : Cursors.Hand);
        UpdateEraserCursor(e.GetPosition(Viewport));
        if (_draggingCurveHandle && _pendingCurve is not null)
        {
            _curveControl = e.GetPosition(AnnotationCanvas);
            _pendingCurve.Data = AnnotationFactory.CurvedArrowGeometry(
                _curveFrom, _curveControl, _curveTo, _curveThickness);
            UpdateCurveHandleVisual();
            return;
        }
        if (_activeHandle >= 0)
        {
            DragResize(e.GetPosition(AnnotationCanvas));
            return;
        }
        if (_marqueeSelecting)
        {
            var marqueePos = e.GetPosition(AnnotationCanvas);
            // Survey latches `active` once the drag clears MIN_DRAG_PX and never clears it
            // (useSVGInteraction.js:1159), and draws no band below the threshold.
            _marqueeEnd = marqueePos;
            _marqueeArmed |= MarqueeSelection.IsDrag(_marqueeStart, marqueePos);
            if (_lassoSelect) { AddLassoPoint(marqueePos); return; }
            if (_marqueeArmed) ShowMarquee(marqueePos);
            return;
        }
        if (_movingCalloutBox && _selected is CalloutAnnotation boxCallout)
        {
            var posMove = e.GetPosition(AnnotationCanvas);
            var d = posMove - _moveLast;
            if (d.X != 0 || d.Y != 0)
            {
                NudgeCalloutBox(boxCallout, d.X, d.Y);
                _moveTotal += d;
                _moveLast = posMove;
                UpdateSelectionVisual();
            }
            return;
        }
        if (_movingSelection && _selected is not null)
        {
            // Survey 2026-04-20: mid-drag Shift on a counter swaps the move for an orbit around
            // the frozen nub tip, matching the creation-time gesture (useSVGInteraction.js:1199-1240).
            if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0 && _selection.Count == 1
                && _selected is Grid stepBadge
                && stepBadge.Tag is AnnotationData { Type: AnnotationData.TypeStep } stepMeta)
            {
                _movingSelection = false;
                HideSnapGuides();
                BeginCounterOrbit(stepBadge, stepMeta, e.GetPosition(AnnotationCanvas), shift: true);
                return;
            }
            var posMove = e.GetPosition(AnnotationCanvas);
            _moveRaw += posMove - _moveLast;
            _moveLast = posMove;
            var d = SnappedMove(_moveRaw) - _moveTotal;
            if (d.X != 0 || d.Y != 0)
            {
                foreach (UIElement el in SelectionList())
                {
                    MoveElement(el, d.X, d.Y);
                    // It is now over different pixels, so a pixel-backed mark has to show
                    // them. Rate-limited inside RefreshRedaction; a skipped frame is queued.
                    RefreshRedaction(el);
                }
                _moveTotal += d;
                UpdateSelectionVisual();
            }
            ShowSnapGuides();
            return;
        }
        if (_tool == EditorTool.Eyedropper && !_dragging)
        {
            Point sample = e.GetPosition(AnnotationCanvas);
            UpdateEyedropperSwatch(sample);
            UpdateEyedropperLoupe(sample);
            return;
        }
        if (!_dragging) return;
        var pos = e.GetPosition(AnnotationCanvas);

        switch (_tool)
        {
            case EditorTool.Arrow when _activeShape is Path arrow:
            {
                // Survey (SVGAnnotationLayer.jsx:8058-8085, owner 2026-10-02): "the preview IS
                // the mark", built by the commit builder, so its dash and heads are what lands
                // on release. A short drag is still just a dot until it has a direction.
                var (tail, head) = ArrowEnds(_dragStart, pos);
                arrow.Data = (head - tail).Length < 0.5
                    ? LineCurve.Stroke(tail, head, null)
                    : AnnotationFactory.ArrowGeometry(tail, head, arrow.StrokeThickness,
                        _arrowhead, _startArrowhead, thin: _arrowStyle == ArrowStyle.Thin, mid: null);
                break;
            }
            case EditorTool.Callout:
                UpdateCalloutPreview(_dragStart, CalloutLayout.PushBoxOffTip(_dragStart, pos));
                break;
            case EditorTool.Text:
                // Survey's preview only appears once the pointer has moved past 10 SCREEN px
                // on either axis (PDFViewer.jsx:31477-31487); below that nothing is drawn.
                if (TextDragExceedsThreshold(pos))
                {
                    SetTextPreviewStyle();
                    ShowDragRect(ShapeConstraint.BoxFromDrag(_dragStart, pos, square: false), dim: false);
                }
                else
                {
                    HideDragRect();
                }
                break;
            case EditorTool.CurvedArrow when _activeShape is Path curve:
                curve.Data = AnnotationFactory.CurvedArrowGeometry(
                    _dragStart, AnnotationFactory.DefaultCurveControl(_dragStart, pos), pos, _thickness);
                break;
            case EditorTool.Line when _activeShape is Path linePath:
                linePath.Data = LineCurve.Stroke(_dragStart, pos, null);
                break;
            case EditorTool.Rectangle or EditorTool.Ellipse when _activeShape is not null:
                var r = ShapeConstraint.BoxFromDrag(_dragStart, pos, square: false);
                Canvas.SetLeft(_activeShape, r.X);
                Canvas.SetTop(_activeShape, r.Y);
                _activeShape.Width = Math.Max(1, r.Width);
                _activeShape.Height = Math.Max(1, r.Height);
                if (_activeShape is BoxCloudShape cloud)
                    cloud.Rebuild(CloudBoxType(_tool), _cloudIntensity);
                break;
            case EditorTool.Freehand or EditorTool.Highlighter when _activeShape is Path { Tag: PaperInk.LiveStroke live }:
                live.Append(e.CanvasSamples);
                break;
            case EditorTool.Eraser:
                // Same 0.2 gate the ink tools use (FabricEraserCanvas.jsx:2197-2205), over
                // coalesced samples, so erase coverage tracks the pointer at the same density.
                foreach (var sample in e.CanvasSamples)
                {
                    if (_eraserPoints.Count > 0 &&
                        (sample - _eraserPoints[^1]).Length < PaperInk.LiveMinDistance) continue;
                    if (_eraserPoints.Count > 0) EraseLive(_eraserPoints[^1], sample);
                    _eraserPoints.Add(sample);
                }
                break;
            case EditorTool.Redact when _activeShape is System.Windows.Shapes.Rectangle mark:
                // The mark itself IS the preview: the effect runs on the pixels under the
                // rubber band as it grows, instead of a dashed box that only becomes a
                // redaction after the mouse comes up.
                UpdateRedactionPreview(
                    mark, ShapeConstraint.BoxFromDrag(_dragStart, ClampToSurface(pos), square: false),
                    force: false);
                break;
            case EditorTool.Magnifier when _activeShape is System.Windows.Shapes.Rectangle bubble:
                UpdateMagnifierPreview(
                    bubble, ShapeConstraint.BoxFromDrag(_dragStart, ClampToSurface(pos), square: false),
                    force: false);
                break;
            case EditorTool.Spotlight:
                ShowDragRect(new Rect(_dragStart, ClampToSurface(pos)), dim: true);
                break;
            case EditorTool.Crop:
                ShowDragRect(CropSelectionRect(pos), dim: true);
                break;
        }
    }

    internal void PointerUp(PointerArgs e)
    {
        QueueCanvasBoundsRefresh();
        if (_sourceOperationActive) return;
        if (_counterDrag is not null && e.ChangedButton == MouseButton.Left)
        {
            ApplyCounterDragMove(e.GetPosition(AnnotationCanvas));
            CommitCounterDrag();
            e.Handled = true;
            return;
        }
        if (_panning && e.ChangedButton is MouseButton.Middle or MouseButton.Left)
        {
            EndPan();
            return;
        }
        if (e.ChangedButton != MouseButton.Left) return;
        if (_textDragging)
        {
            TextSelectPointerUp();
            e.Handled = true;
            return;
        }
        if (_draggingCurveHandle)
        {
            // The handle stays live (and re-draggable) until a click elsewhere commits.
            _draggingCurveHandle = false;
            Viewport.ReleaseMouseCapture();
            return;
        }
        if (_activeHandle >= 0)
        {
            EndResize();
            return;
        }
        if (_marqueeSelecting)
        {
            EndMarquee(e.GetPosition(AnnotationCanvas));
            return;
        }
        if (_movingSelection || _movingCalloutBox)
        {
            EndMove();
            return;
        }
        if (!_dragging) return;
        _dragging = false;
        var pos = e.GetPosition(AnnotationCanvas);
        var shape = _activeShape;
        _activeShape = null;
        Viewport.ReleaseMouseCapture();

        switch (_tool)
        {
            case EditorTool.Arrow or EditorTool.Line:
                if (shape is null) return;
                pos = ShapeConstraint.SnapLineEnd(_dragStart, pos, snap: false);
                if ((pos - _dragStart).Length < 3)
                {
                    AnnotationCanvas.Children.Remove(shape);
                }
                else
                {
                    // Only an ARROW has a direction to invert, so a line keeps the raw drag.
                    var (tail, head) = _tool == EditorTool.Arrow
                        ? ArrowEnds(_dragStart, pos)
                        : (_dragStart, pos);
                    if (shape is Path livePath)
                    {
                        EndLinePreviewStyle(livePath, _tool == EditorTool.Arrow ? livePath.Stroke : null);
                        livePath.Data = _tool == EditorTool.Arrow
                            ? AnnotationFactory.ArrowGeometry(tail, head, livePath.StrokeThickness,
                                _arrowhead, _startArrowhead, thin: _arrowStyle == ArrowStyle.Thin,
                                mid: null)
                            : LineCurve.Stroke(tail, head, null);
                    }
                    var strokeData = AnnotationData.ForStroke(
                        _tool == EditorTool.Arrow ? AnnotationData.TypeArrow : AnnotationData.TypeLine,
                        new[] { tail, head }, StrokeColorOf(shape), shape.StrokeThickness,
                        _lineStyle,
                        _tool == EditorTool.Arrow ? _arrowhead : ArrowheadStyle.None,
                        _tool == EditorTool.Arrow ? _startArrowhead : ArrowheadStyle.None);
                    if (_tool == EditorTool.Arrow) strokeData.Style = _arrowStyle.ToString();
                    shape.Tag = strokeData;
                    PushAddElement(shape);
                }
                return;
            case EditorTool.Callout:
                HideDragRect();
                ClearCalloutPreview();
                // Survey: a drag shorter than 4 page-px is a cancel, not a default callout
                // (SVGAnnotationLayer.jsx:1113-1117) - no stray 0x0 callout is committed.
                if ((pos - _dragStart).Length < CalloutLayout.MinDrag) return;
                Point boxOrigin = CalloutLayout.PushBoxOffTip(_dragStart, pos);
                // Survey switches out of the creation tool as edit mode opens, so the next
                // page click commits the editor instead of starting another callout. Done
                // BEFORE the editor exists, or OnToolChecked's CommitText would delete it.
                CheckToolButton(EditorTool.Select);
                CommitCallout(_dragStart, boxOrigin);
                return;
            case EditorTool.CurvedArrow:
                if (shape is not Path curve) return;
                if ((pos - _dragStart).Length < 3) AnnotationCanvas.Children.Remove(curve);
                else
                {
                    EndLinePreviewStyle(curve, curve.Stroke);
                    BeginCurveEdit(curve, _dragStart, pos);
                }
                return;
            case EditorTool.Text:
                HideDragRect();
                ResetDragRectStyle();
                // Survey decides click-vs-drag on pointer UP with the same 10 screen px test
                // (PDFViewer.jsx:31502 `isDrag = dx > 10 || dy > 10`).
                if (!TextDragExceedsThreshold(pos))
                {
                    // With the text tool armed, a plain click INSIDE an existing textbox
                    // re-opens it instead of creating a new one (PDFViewer.jsx:31502-31519).
                    if (HitTestAnnotation(_dragStart) is FrameworkElement hit &&
                        hit.Tag is AnnotationData { Type: AnnotationData.TypeText })
                    {
                        BeginTextReEdit(hit);
                        return;
                    }
                    PlaceText(_dragStart);
                }
                else
                {
                    PlaceTextInBox(ShapeConstraint.BoxFromDrag(_dragStart, pos, square: false));
                }
                return;
            case EditorTool.Rectangle or EditorTool.Ellipse:
                if (shape is null) return;
                var r = ShapeConstraint.BoxFromDrag(_dragStart, pos, square: false);
                // Survey rejects the commit unless BOTH axes exceed 2 px
                // (annotationCreationCommit.js:150), so no 1x200 sliver survives.
                if (r.Width <= 2 || r.Height <= 2)
                {
                    AnnotationCanvas.Children.Remove(shape);
                }
                else
                {
                    // Prefer the element's own placement (set during the drag); the
                    // mouse-up rect is only a fallback for a release without a move.
                    double bx = Canvas.GetLeft(shape), by = Canvas.GetTop(shape);
                    var bounds = double.IsNaN(bx) || double.IsNaN(by) ||
                                 double.IsNaN(shape.Width) || double.IsNaN(shape.Height)
                        ? r
                        : new Rect(bx, by, shape.Width, shape.Height);
                    var (strokeColor, fillColor) = AnnotationStyle.EnforceOneVisible(
                        StrokeColorOf(shape), CurrentFillBrush());
                    // Survey offers Cloud on every region marker, ellipse included; this used
                    // to downgrade an ellipse cloud to Solid because CreateBoxShape could only
                    // build a rectangle one.
                    var lineStyle = _lineStyle;
                    var shapeData = AnnotationData.ForShape(
                        _tool == EditorTool.Rectangle ? AnnotationData.TypeRectangle : AnnotationData.TypeEllipse,
                        bounds, strokeColor, shape.StrokeThickness, _fillMode, fillColor, lineStyle,
                        _cloudIntensity);
                    shape.Tag = shapeData;
                    PushAddElement(shape);
                }
                return;
            case EditorTool.Freehand or EditorTool.Highlighter:
                if (shape is Path { Tag: PaperInk.LiveStroke live } stroke)
                {
                    live.Append(e.CanvasSamples);
                    // Keep even a sub-pixel release that the motion filter discarded.
                    if (pos != live.Points[^1]) live.Points.Add(pos);
                    var pts = live.Points;
                    AnnotationCanvas.Children.Remove(stroke);
                    bool highlighter = _tool == EditorTool.Highlighter;
                    double width = highlighter
                        ? AnnotationStyle.HighlighterWidth(_penSize)
                        : AnnotationStyle.ClampSize(_penSize);
                    Color inkColor = highlighter ? AnnotationStyle.HighlighterColor : AnnotationStyle.Opaque(_color);
                    var ink = AnnotationFactory.CreateInk(pts, inkColor, width, highlighter);
                    ink.Tag = AnnotationData.ForStroke(
                        highlighter ? AnnotationData.TypeHighlighter : AnnotationData.TypeFreehand,
                        pts, inkColor, width);
                    AnnotationCanvas.Children.Add(ink);
                    if (highlighter)
                        RefreshHighlighterFill(ink);
                    // Survey never auto-selects a freehand commit: "Do NOT auto-select pen
                    // strokes or highlighter paths" (PageAnnotationLayer.jsx:5246-5247).
                    PushAddElement(ink, select: false);
                }
                else if (shape is not null) AnnotationCanvas.Children.Remove(shape);
                return;
            case EditorTool.Eraser:
                ApplyEraserStroke(pos);
                return;
            case EditorTool.Magnifier:
            {
                if (shape is not System.Windows.Shapes.Rectangle bubble) return;
                var bounds = ShapeConstraint.BoxFromDrag(_dragStart, ClampToSurface(pos), square: false);
                if (bounds.Width < 12 || bounds.Height < 12)
                {
                    // A callout smaller than its own border is not a callout.
                    AnnotationCanvas.Children.Remove(bubble);
                    return;
                }
                UpdateMagnifierPreview(bubble, bounds, force: true);
                Point focus = MagnifierLayout.ClampFocus(
                    MagnifierLayout.DefaultFocus(bounds), new Size(_sourceWidth, _sourceHeight));
                bubble.Tag = AnnotationData.ForMagnifier(
                    bounds, focus, _magnification, StrokeColorOf(bubble), bubble.StrokeThickness);
                PushAddElement(bubble);
                return;
            }
            case EditorTool.Redact:
            {
                if (shape is not System.Windows.Shapes.Rectangle mark) return;
                var area = ShapeConstraint.BoxFromDrag(_dragStart, ClampToSurface(pos), square: false);
                if (area.Width < 3 || area.Height < 3)
                {
                    AnnotationCanvas.Children.Remove(mark);
                    return;
                }
                if (RedactTextOnlyCheck.IsChecked == true)
                {
                    // The dragged rectangle was only ever the SEARCH area: what lands is one
                    // mark per word, so photos and graphics inside it stay visible.
                    AnnotationCanvas.Children.Remove(mark);
                    RunEditorAction(() => RedactTextInRegionAsync(area));
                    return;
                }
                UpdateRedactionPreview(mark, area, force: true);
                mark.Tag = AnnotationData.ForRedaction(area, _redactStyle, _redactStrength, _activeRedactSeed);
                PushAddElement(mark);
                return;
            }
            case EditorTool.Spotlight:
                HideDragRect();
                var hole = new Rect(_dragStart, ClampToSurface(pos));
                if (hole.Width >= 2 && hole.Height >= 2)
                {
                    var spot = AnnotationFactory.CreateSpotlight(
                        new Size(_source.Width, _source.Height), hole);
                    spot.Tag = AnnotationData.ForSpotlight(new Size(_source.Width, _source.Height), hole);
                    AnnotationCanvas.Children.Add(spot);
                    PushAddElement(spot);
                }
                return;
            case EditorTool.Crop:
                var sel = CropSelectionRect(pos);
                var px = ToPixelRect(sel);
                if (px.Width < 2 || px.Height < 2)
                {
                    ClearCropPreview();
                    return;
                }
                _pendingCrop = px;
                ShowDragRect(sel, dim: true);
                CropPanel.Visibility = Visibility.Visible;
                ShowCropAdjustHandles(); // 8 handles to fine-tune the rect before Apply
                return;
        }
    }

    /// <summary>The annotation type a box tool's cloud is built for. Anything that is not the
    /// ellipse tool walks as a rectangle, which is also the right fallback.</summary>
    private static string CloudBoxType(EditorTool tool) =>
        tool == EditorTool.Ellipse ? AnnotationData.TypeEllipse : AnnotationData.TypeRectangle;

    private void DrawMouseDown(Point pos, PointerArgs e)
    {
        bool hadOpenText = _activeText is not null;
        CommitText();
        bool inImage = pos.X >= 0 && pos.Y >= 0 && pos.X <= _source.Width && pos.Y <= _source.Height;

        // Clicking an existing mark selects it instead of stacking a new one on top.
        // Region effects act on the image under the drag; they never pick up a mark.
        // The Text tool is excluded: Survey's text overlay owns the whole page, so a press
        // over an existing mark starts the drag-to-size gesture and only the RELEASE decides
        // between re-editing that textbox and creating a new one (PDFViewer.jsx:31491-31521).
        if (_tool is not (EditorTool.Eraser or EditorTool.Eyedropper or EditorTool.Crop or EditorTool.Pan
                or EditorTool.Redact or EditorTool.Magnifier or EditorTool.Spotlight or EditorTool.Text)
            && HitTestAnnotation(pos) is { } existing)
        {
            Select(existing);
            if (e.ClickCount == 2 && existing is FrameworkElement fe && fe.Tag is AnnotationData tm)
            {
                if (tm.Type == AnnotationData.TypeText)
                {
                    BeginTextReEdit(fe);
                    e.Handled = true;
                    return;
                }
                if (tm.Type == AnnotationData.TypeCallout && fe is CalloutAnnotation callout)
                {
                    BeginCalloutReEdit(callout);
                    e.Handled = true;
                    return;
                }
                // Survey's double-click edit mode does not depend on the armed tool
                // (handleAnnotationDoubleClick): a counter, line or arrow opens its frame here too.
                if (TryEnterBboxEdit(fe, tm))
                {
                    e.Handled = true;
                    return;
                }
            }
            if (existing is CalloutAnnotation existingCallout && CalloutBoxContains(existingCallout, pos))
            {
                _movingCalloutBox = true;
                _calloutBoxBefore = existingCallout.Layout;
            }
            else
                _movingSelection = !SelectionLocked();
            _moveLast = pos;
            _moveTotal = new Vector();
            ResetMoveSnap();
            Viewport.CaptureMouse();
            e.Handled = true;
            return;
        }

        // Survey handleSvgPointerDown: with any tool but Select, a press on empty canvas
        // deselects at once ("Not select tool - existing deselect behavior"). Without this a
        // freshly drawn or turned mark kept its frame and grabbers after a click off it.
        if (_selected is not null || _selection.Count > 0)
            Select(null);

        if (_tool == EditorTool.Text)
        {
            // Survey: click places a default box; drag sizes the box. A click that
            // just committed an open editor must not immediately open another.
            if (!hadOpenText)
            {
                _dragStart = pos;
                _dragging = true;
                Viewport.CaptureMouse();
                // Nothing is shown until the 10 screen px deadband is crossed.
            }
            e.Handled = true;
            return;
        }
        if (_tool == EditorTool.Step)
        {
            // Survey places a counter by press-drag-release, not by click
            // (PDFViewer.jsx:31727-31790); PointerUp commits it.
            BeginStepPlacement(pos);
            e.Handled = true;
            return;
        }
        if (_tool == EditorTool.Eyedropper)
        {
            if (inImage) SampleEyedropper(pos);
            e.Handled = true;
            return;
        }
        if (_tool == EditorTool.Eraser)
        {
            _eraserPoints.Clear();
            _eraserPoints.Add(pos);
            // Survey snapshots mode + radius into pointer.gestureConfig at pointer-down:
            // "Gesture behavior is immutable after pointer-down. Toolbar updates affect the
            // next gesture only" (FabricEraserCanvas.jsx:2146-2152).
            _gestureEraserSize = AnnotationStyle.ClampEraserSize(_eraserSize);
            _gestureEraserPartial = _eraserPartial;
            _dragStart = pos;
            _dragging = true;
            Viewport.CaptureMouse();
            // A stationary press already carves under the ring (FabricEraserCanvas.jsx:2174).
            EraseLive(pos, pos);
            e.Handled = true;
            return;
        }

        _dragStart = _tool is EditorTool.Redact or EditorTool.Crop or EditorTool.Magnifier or EditorTool.Spotlight
            ? ClampToSurface(pos) : pos;
        _dragging = true;
        Viewport.CaptureMouse();
        _thickness = ActiveSize();
        double strokeWidth = _tool == EditorTool.Highlighter
            ? AnnotationStyle.HighlighterWidth(_penSize)
            : _tool is EditorTool.Text or EditorTool.Callout
                ? _shapeSize
                : _thickness;

        // New shapes/arrows/lines pick up the current opacity by baking it into the brush alpha.
        var (stroke, fill) = AnnotationStyle.EnforceOneVisible(CurrentStrokeBrush(), CurrentFillBrush());
        var brush = new SolidColorBrush(stroke);
        var fillBrush = fill.A == 0 ? ShapeFillBrush.Create(_fillMode, stroke) : new SolidColorBrush(fill);
        switch (_tool)
        {
            case EditorTool.Arrow:
                _activeShape = new Path
                {
                    Stroke = brush,
                    Fill = brush,
                    StrokeThickness = strokeWidth,
                    StrokeLineJoin = PenLineJoin.Round,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    Data = LineCurve.Stroke(_dragStart, _dragStart, null),
                };
                ApplyLinePreviewStyle(_activeShape, strokeWidth);
                break;
            case EditorTool.CurvedArrow:
                _activeShape = new Path
                {
                    Stroke = brush,
                    Fill = brush,
                    StrokeThickness = strokeWidth,
                    StrokeLineJoin = PenLineJoin.Round,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    Data = AnnotationFactory.CurvedArrowGeometry(_dragStart, _dragStart, _dragStart, strokeWidth),
                };
                ApplyLinePreviewStyle(_activeShape, strokeWidth);
                break;
            case EditorTool.Line:
                _activeShape = new Path
                {
                    Stroke = brush,
                    StrokeThickness = strokeWidth,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    StrokeLineJoin = PenLineJoin.Round,
                    Data = LineCurve.Stroke(pos, pos, null),
                };
                ApplyLinePreviewStyle(_activeShape, strokeWidth);
                break;
            case EditorTool.Rectangle:
            case EditorTool.Ellipse:
                if (_lineStyle == LineBorderStyle.Cloud)
                {
                    _activeShape = AnnotationFactory.CreateBoxShape(CloudBoxType(_tool),
                        new Rect(pos.X, pos.Y, 1, 1), stroke, fill, strokeWidth, _lineStyle, _cloudIntensity);
                }
                else
                {
                    // Survey commits rx:0/ry:0 and renders <rect> with no rx — square corners
                    // during the drag and after release (annotationCreationCommit.js:180-181).
                    _activeShape = _tool == EditorTool.Ellipse
                        ? new Ellipse { Stroke = brush, StrokeThickness = strokeWidth, Fill = fillBrush }
                        : new Rectangle { Stroke = brush, StrokeThickness = strokeWidth, Fill = fillBrush };
                    AnnotationFactory.ApplyDash(_activeShape, _lineStyle);
                }
                Canvas.SetLeft(_activeShape, pos.X);
                Canvas.SetTop(_activeShape, pos.Y);
                break;
            case EditorTool.Freehand:
            case EditorTool.Highlighter:
                var live = new PaperInk.LiveStroke(pos);
                bool blend = _tool == EditorTool.Highlighter;
                _activeShape = new Path
                {
                    Stroke = blend
                        ? HighlighterPreviewBrush()
                        : new SolidColorBrush(AnnotationStyle.Opaque(_color)),
                    StrokeThickness = blend
                        ? AnnotationStyle.HighlighterWidth(_penSize)
                        : AnnotationStyle.ClampSize(_penSize),
                    StrokeLineJoin = PenLineJoin.Round,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    Data = live.Geometry,
                    Tag = live,
                };
                break;
            case EditorTool.Callout:
                ShowDragRect(new Rect(_dragStart, _dragStart), dim: false);
                break;
            case EditorTool.Redact:
                _activeShape = BeginRedaction(new Rect(_dragStart, _dragStart));
                break;
            case EditorTool.Magnifier:
                _activeShape = BeginMagnifier(new Rect(_dragStart, _dragStart));
                break;
            case EditorTool.Spotlight:
                ShowDragRect(new Rect(_dragStart, _dragStart), dim: true);
                break;
            case EditorTool.Crop:
                ClearCropPreview();
                ShowDragRect(new Rect(_dragStart, _dragStart), dim: true);
                break;
        }

        if (_activeShape is not null)
            AnnotationCanvas.Children.Add(_activeShape);
    }

    /// <summary>
    /// Survey's eraser ring (FabricEraserCanvas.jsx:2435-2450): a 1px rgba(17,24,39,.9)
    /// border over an rgba(255,255,255,.18) fill with a 1px rgba(255,255,255,.72) halo, so
    /// it reads on any background. Only the diameter scales with zoom - updateEraserCursor
    /// (:487-500) scales width/height/transform and nothing else, so both rings stay
    /// hairlines. WPF strokes straddle the geometry, so the dark ring is drawn at d-1 and
    /// the halo at d+1 to land where the CSS border-box border and its box-shadow do.
    /// </summary>
    private void UpdateEraserCursor(Point viewportPos)
    {
        if (EraserCursor is null) return;
        if (_tool != EditorTool.Eraser || _panning || _spaceDown)
        {
            EraserCursor.Visibility = Visibility.Collapsed;
            if (EraserCursorHalo is not null) EraserCursorHalo.Visibility = Visibility.Collapsed;
            return;
        }
        double d = AnnotationStyle.ClampEraserSize(_eraserSize) * _zoom;
        double ring = Math.Max(1, d - 1);
        EraserCursor.Width = EraserCursor.Height = ring;
        Canvas.SetLeft(EraserCursor, viewportPos.X - ring / 2);
        Canvas.SetTop(EraserCursor, viewportPos.Y - ring / 2);
        EraserCursor.Visibility = Visibility.Visible;
        if (EraserCursorHalo is not null)
        {
            double halo = Math.Max(1, d + 1);
            EraserCursorHalo.Width = EraserCursorHalo.Height = halo;
            Canvas.SetLeft(EraserCursorHalo, viewportPos.X - halo / 2);
            Canvas.SetTop(EraserCursorHalo, viewportPos.Y - halo / 2);
            EraserCursorHalo.Visibility = Visibility.Visible;
        }
    }

    private static Color StrokeColorOf(Shape shape) =>
        shape.Stroke is SolidColorBrush brush ? brush.Color : Colors.White;

    /// <summary>
    /// Survey commitInterruptedPointer (FabricEraserCanvas.jsx:2081-2098): a gesture cut short
    /// by pointercancel, a lost capture or a mid-swipe zoom COMMITS what it already carved,
    /// because - in Survey's own words - "silently un-erasing that work reads as 'the eraser
    /// randomly doesn't take'". It routes through the normal release path (queueEraserCommit ->
    /// applyEraserAndCommit), so the whole-gesture carve and its single undo entry both happen,
    /// and pointerRef is nulled FIRST so nothing leaks into the next gesture.
    /// Dropping the carve was worse than losing it: the preview mutation stayed painted with no
    /// undo step, and the stale _eraseBefore snapshots made the NEXT gesture recompute those
    /// strokes from their pristine originals - visibly restoring erased ink.
    /// </summary>
    private void CommitInterruptedEraser()
    {
        if (_tool == EditorTool.Eraser && _eraserPoints.Count > 0)
            ApplyEraserStroke(_eraserPoints[^1]);
        _eraserPoints.Clear();
        _eraseBefore.Clear();
        _eraseRemoved.Clear();
    }

    private void AbortDrag()
    {
        if (!_dragging) return;
        QueueCanvasBoundsRefresh();
        CommitInterruptedEraser();
        _dragging = false;
        _eraserPoints.Clear();
        if (_activeShape is not null)
        {
            AnnotationCanvas.Children.Remove(_activeShape);
            _activeShape = null;
        }
        ClearCalloutPreview();
        if (_pendingCrop is null) HideDragRect();
    }

    /// <summary>
    /// Survey's creation ghost (SVGAnnotationLayer.jsx:4855-4949): fixed slate chrome at 0.6
    /// opacity with 5,5 dashes and a solid triangle head - deliberately NOT the toolbar style,
    /// so the committed callout (solid, full opacity, user style) is visually distinct.
    /// </summary>
    private void UpdateCalloutPreview(Point tip, Point boxOrigin)
    {
        var layout = CalloutLayout.FromDrag(tip, boxOrigin,
            descender: CalloutLayout.DefaultFontSize * CalloutLayout.DescenderRatio);
        var ghost = Color.FromRgb(0x1E, 0x29, 0x3B);
        var clear = Color.FromArgb(0, 0, 0, 0);
        if (_previewCallout is null)
        {
            _previewCallout = AnnotationFactory.CreateCallout(
                layout, "", ghost, clear, 2, ArrowheadStyle.SolidTriangle,
                LineBorderStyle.Dashed, CalloutLayout.DefaultFontSize, CalloutLayout.DefaultFontFamily);
            _previewCallout.IsHitTestVisible = false;
            AnnotationCanvas.Children.Add(_previewCallout);
        }
        else
        {
            _previewCallout.Apply(layout, "", ghost, clear, 2, ArrowheadStyle.SolidTriangle,
                LineBorderStyle.Dashed, CalloutLayout.DefaultFontSize, CalloutLayout.DefaultFontFamily);
        }
        _previewCallout.ApplyGhost();
    }

    private void ClearCalloutPreview()
    {
        if (_previewCallout is null) return;
        AnnotationCanvas.Children.Remove(_previewCallout);
        _previewCallout = null;
    }

    private Point ClampToSurface(Point p) =>
        new(Math.Clamp(p.X, 0, _source.Width), Math.Clamp(p.Y, 0, _source.Height));

    private SD.Rectangle ToPixelRect(Rect r)
    {
        var px = new SD.Rectangle(
            (int)Math.Round(r.X), (int)Math.Round(r.Y),
            (int)Math.Round(r.Width), (int)Math.Round(r.Height));
        px.Intersect(new SD.Rectangle(0, 0, _source.Width, _source.Height));
        return px;
    }

    // ------------------------------------------------------- crop constraints

    /// <summary>
    /// Crop selection from the drag anchor to <paramref name="pos"/>: constrained to
    /// the preset ratio when one is active, and with edges snapped to the image.
    /// </summary>
    private Rect CropSelectionRect(Point pos) =>
        CropSelectionLayout.Calculate(
            new Size(_source.Width, _source.Height),
            _dragStart,
            pos,
            _cropRatio,
            CropSnapPx);

    // ------------------------------------------------------ curved arrow tool

    /// <summary>Enters the pending state: the released arrow shows a draggable control-point handle.</summary>
    private void BeginCurveEdit(Path curve, Point from, Point to)
    {
        _pendingCurve = curve;
        _curveFrom = from;
        _curveTo = to;
        _curveControl = AnnotationFactory.DefaultCurveControl(from, to);
        _curveThickness = _thickness;
        UpdateCurveHandleVisual();
    }

    /// <summary>Commits the pending curved arrow as a normal selectable annotation (one undo entry).</summary>
    private void CommitPendingCurve()
    {
        var curve = _pendingCurve;
        if (curve is null) return;
        _pendingCurve = null;
        _draggingCurveHandle = false;
        CurveHandle.Visibility = Visibility.Collapsed;
        curve.Tag = AnnotationData.ForStroke(AnnotationData.TypeCurvedArrow,
            new[] { _curveFrom, _curveControl, _curveTo }, StrokeColorOf(curve), curve.StrokeThickness);
        PushAddElement(curve); // already on the canvas; records add for undo/redo
    }

    private void CancelPendingCurve()
    {
        var curve = _pendingCurve;
        if (curve is null) return;
        _pendingCurve = null;
        _draggingCurveHandle = false;
        CurveHandle.Visibility = Visibility.Collapsed;
        AnnotationCanvas.Children.Remove(curve);
    }

    private void AbortCurveHandle() => _draggingCurveHandle = false;

    /// <summary>Positions the control-point handle; sized in screen px regardless of zoom.</summary>
    private void UpdateCurveHandleVisual()
    {
        if (_pendingCurve is null)
        {
            CurveHandle.Visibility = Visibility.Collapsed;
            return;
        }
        double d = 10 / _zoom;
        CurveHandle.Width = d;
        CurveHandle.Height = d;
        CurveHandle.StrokeThickness = 1.5 / _zoom;
        Canvas.SetLeft(CurveHandle, _curveControl.X - d / 2);
        Canvas.SetTop(CurveHandle, _curveControl.Y - d / 2);
        CurveHandle.Visibility = Visibility.Visible;
    }

    // -------------------------------------------------------- eyedropper tool

    /// <summary>
    /// Samples the SOURCE bitmap (annotations are vector overlays, so the source is
    /// the correct ground truth), makes it the stroke color, and returns to the tool
    /// that was active before the eyedropper.
    /// </summary>
    private void SampleEyedropper(Point pos)
    {
        // A sampled color rarely matches a preset swatch, so it lands in the persistent
        // custom swatch (and current-color indicator) instead of clearing the selection.
        var sampled = EyedropperSampler.SampleClamped(_source, pos);
        ApplyCustomColor(sampled);
        if (_colorPickerBuilt) SyncColorPickerInputs(sampled);
        EyedropSwatch.Visibility = Visibility.Collapsed;
        EyedropLoupe.Visibility = Visibility.Collapsed;
        bool reopenPicker = _reopenPickerAfterSample;
        _reopenPickerAfterSample = false;
        CheckToolButton(_toolBeforeEyedropper);
        // Reopened AFTER the tool switch, so UpdateContextPanels cannot collapse it again.
        if (reopenPicker) ColorPickerPopup.IsOpen = true;
    }

    /// <summary>Hover preview: a small swatch + hex readout near the cursor while the eyedropper is active.</summary>
    private void UpdateEyedropperSwatch(Point pos)
    {
        EyedropperPreview preview = EyedropperSampler.Preview(_source, pos, _zoom);
        if (!preview.Visible)
        {
            EyedropSwatch.Visibility = Visibility.Collapsed;
            EyedropLoupe.Visibility = Visibility.Collapsed;
            return;
        }

        EyedropColorRect.Fill = new SolidColorBrush(preview.Color);
        EyedropHexText.Text = preview.Hex;
        EyedropSwatch.RenderTransform = new ScaleTransform(preview.Scale, preview.Scale);
        Canvas.SetLeft(EyedropSwatch, preview.Left);
        Canvas.SetTop(EyedropSwatch, preview.Top);
        EyedropSwatch.Visibility = Visibility.Visible;
    }

    // ------------------------------------------------------------ select tool

    private bool _marqueeSelecting;
    private bool _marqueeArmed;
    private Point _marqueeStart, _marqueeEnd;
    private MarqueeMode? _marqueeOverride;

    // Survey useSVGInteraction: Space flips the selection rule for this gesture only.
    internal bool HandleMarqueeKey(Key key, bool repeat)
    {
        if (!_marqueeSelecting || key is not (Key.Space or Key.Escape)) return false;
        if (key == Key.Escape)
        {
            _marqueeSelecting = _marqueeArmed = _marqueeShift = _marqueeAlt = false;
            HideDragRect();
            ResetDragRectStyle();
            HideLasso();
            Viewport.ReleaseMouseCapture();
        }
        else if (!repeat)
        {
            var mode = _marqueeOverride ?? (_lassoSelect
                ? LassoModeFromTrail(_lassoPoints, _zoom)
                : MarqueeSelection.ModeFor(_marqueeStart, _marqueeEnd));
            _marqueeOverride = mode == MarqueeMode.Window ? MarqueeMode.Crossing : MarqueeMode.Window;
            if (_lassoSelect) DrawLasso();
            else if (_marqueeArmed) ShowMarquee(_marqueeEnd);
        }
        return true;
    }
    // Survey freezes the modifiers on the marquee state at pointer-down (useSVGInteraction.js:1118,
    // :1123) and the release reads only those, so a mid-drag Shift/Alt cannot change the outcome.
    private bool _marqueeShift;
    private bool _marqueeAlt;

    /// <summary>
    /// Survey's post-drag dblclick guard (useSVGInteraction.js:250-257, 770-776): a
    /// click-to-select followed by a click-and-drag emits a spurious dblclick that must not
    /// open edit mode. Stamped at every drag-commit exit.
    /// </summary>
    private long _justDraggedAt;
    private const long DoubleClickGuardMs = 400;
    private const long EditModeCooldownMs = 300;

    /// <summary>
    /// Survey's bbox edit mode: a double-click on a counter, line or arrow (or WinShot's curved
    /// arrow) swaps its point grabbers for the full frame with resize pills and the rotate
    /// grabber. Rect, ellipse and ink are no-ops there: their single-click chrome is the frame.
    /// </summary>
    private bool TryEnterBboxEdit(FrameworkElement fe, AnnotationData tm)
    {
        if (tm.Locked == true) return false;
        if (tm.Type is not (AnnotationData.TypeStep or AnnotationData.TypeLine
                or AnnotationData.TypeArrow or AnnotationData.TypeCurvedArrow
                or AnnotationData.TypePolygon or AnnotationData.TypePolyline)) return false;
        if (Environment.TickCount64 - _editModeLeftAt < EditModeCooldownMs) return false;
        Select(fe);
        _bboxEditTarget = fe;
        UpdateSelectionVisual();
        return true;
    }

    private void SelectMouseDown(Point pos, PointerArgs e)
    {
        CommitText();
        UIElement? hit = Keyboard.Modifiers == ModifierKeys.None
            && TryGetEditablePoly(out Path poly, out AnnotationData meta)
            && HitPolyEdge(poly, meta, pos) is not null
                ? poly : HitTestAnnotation(pos);
        if (hit is null)
        {
            // Survey does NOT deselect at pointer-down (useSVGInteraction.js:1131-1132) — the
            // release decides, so a Shift-marquee can add to the existing selection.
            _marqueeSelecting = true;
            _marqueeArmed = false;
            _marqueeStart = _marqueeEnd = pos;
            _marqueeOverride = null;
            // PointerArgs carries no modifier state, so read the keyboard here.
            _marqueeShift = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;
            _marqueeAlt = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;
            if (_lassoSelect) BeginLasso(pos);
            Viewport.CaptureMouse();
            e.Handled = true;
            return;
        }
        // Double-click any text annotation (Plain/Bold/Huge TextBlock, Outline Path, or
        // Pill Border) to reopen it for editing; the owning element carries its style.
        if (e.ClickCount == 2 && Environment.TickCount64 - _justDraggedAt >= DoubleClickGuardMs
            && hit is FrameworkElement fe && fe.Tag is AnnotationData tm && tm.Locked != true)
        {
            if (tm.Type == AnnotationData.TypeText)
            {
                BeginTextReEdit(fe);
                e.Handled = true;
                return;
            }
            if (tm.Type == AnnotationData.TypeCallout && fe is CalloutAnnotation callout)
            {
                BeginCalloutReEdit(callout);
                e.Handled = true;
                return;
            }
            // Shift+double-click on an arrow cycles its look. Survey owns the PLAIN
            // double-click on an arrow — it opens bbox edit mode — so the cycle takes the
            // modifier rather than the gesture, and every style it reaches is also a row of
            // the ARROWHEAD dropdown.
            if ((Keyboard.Modifiers & ModifierKeys.Shift) != 0 &&
                tm.Type is AnnotationData.TypeArrow or AnnotationData.TypeCurvedArrow)
            {
                CycleSelectedArrowStyle();
                e.Handled = true;
                return;
            }
            // Survey's bbox edit mode covers counter, line and arrow (and WinShot's curved
            // arrow, which rides on Survey's 'line'); rect/ellipse/ink are explicit no-ops.
            if (TryEnterBboxEdit(fe, tm))
            {
                e.Handled = true;
                return;
            }
        }
        // Survey gates the multi-select toggle on Shift alone (useSVGInteraction.js:536);
        // Ctrl/Cmd is reserved (it means "move the whole callout" there).
        bool additive = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;
        // Survey UX 2026-04-20: Shift-pointerdown on a single-selected counter enters orbit
        // BEFORE the multi-select toggle, or the toggle would always win and the orbit drag
        // could never fire (useSVGInteraction.js:488-533). A movement under ~3px still commits
        // as a plain toggle, so a pure Shift-click is unchanged.
        if (additive && hit is Grid orbitBadge
            && orbitBadge.Tag is AnnotationData { Type: AnnotationData.TypeStep } orbitMeta
            && !(_selection.Count > 1 && _selection.Contains(hit)))
        {
            BeginCounterOrbit(orbitBadge, orbitMeta, pos, shift: true);
            e.Handled = true;
            return;
        }
        // Ctrl-drag leaves a copy behind and drags the copy — the original stays where it is
        // (Survey "Drag a copy", mod+drag; Alt+drag there means "move without snapping").
        // It runs before the selection settles so the drag that follows moves the CLONE.
        if (!additive && (Keyboard.Modifiers & ModifierKeys.Control) != 0 &&
            CloneForAltDrag(hit) is UIElement clone)
            hit = clone;
        if (additive)
            ToggleSelection(hit);
        else if (!(_selection.Count > 1 && _selection.Contains(hit)))
            Select(hit);
        _movingCalloutBox = false;
        _calloutBoxBefore = null;
        if (!additive && hit is CalloutAnnotation calloutHit && CalloutBoxContains(calloutHit, pos))
        {
            _movingCalloutBox = true;
            _calloutBoxBefore = calloutHit.Layout;
        }
        else
            _movingSelection = _selection.Contains(hit) && !SelectionLocked();
        _moveLast = pos;
        _moveTotal = new Vector();
        ResetMoveSnap();
        Viewport.CaptureMouse();
        e.Handled = true;
    }

    /// <summary>
    /// Live rubber band, styled by drag direction: blue and solid dragging right (Window,
    /// takes only what is wholly inside), green and dashed dragging left (Crossing, takes
    /// anything it touches). The AutoCAD convention Survey uses — no modifier to remember.
    /// </summary>
    private void ShowMarquee(Point pos)
    {
        DragRect.StrokeThickness = 1 / _zoom;
        bool window = (_marqueeOverride ?? MarqueeSelection.ModeFor(_marqueeStart, pos)) == MarqueeMode.Window;
        DragRect.Stroke = new SolidColorBrush(window
            ? Color.FromArgb(0xCC, 0x00, 0x64, 0xFF)
            : Color.FromArgb(0xCC, 0x00, 0xC8, 0x64));
        DragRect.Fill = new SolidColorBrush(window
            ? Color.FromArgb(0x26, 0x00, 0x64, 0xFF)
            : Color.FromArgb(0x26, 0x00, 0xC8, 0x64));
        DragRect.StrokeDashArray = window ? null : new DoubleCollection { 5, 5 };
        ShowDragRect(MarqueeSelection.RectFor(_marqueeStart, pos), dim: false);
    }

    /// <summary>
    /// Survey's line/arrow draw-time preview (SVGAnnotationLayer.jsx:8058-8085): since owner
    /// ruling 2026-10-02 "the preview IS the mark" — the user's colour, width, line style and
    /// heads, exactly what lands on release. WinShot still drew the old translucent dashed
    /// guide, so a Solid arrow looked dashed the whole time it was being drawn.
    /// </summary>
    private void ApplyLinePreviewStyle(Shape shape, double strokeWidth)
    {
        _ = strokeWidth;
        shape.Opacity = 1;
        AnnotationFactory.ApplyDash(shape, _lineStyle);
    }

    /// <summary>Swaps a line/arrow preview back to its committed look.</summary>
    private void EndLinePreviewStyle(Shape shape, Brush? fill)
    {
        shape.Opacity = 1;
        shape.Fill = fill;
        AnnotationFactory.ApplyDash(shape, _lineStyle);
    }

    /// <summary>Puts the drag rectangle back to its ordinary look after a marquee or text drag.</summary>
    private void ResetDragRectStyle()
    {
        DragRect.Stroke = (Brush)FindResource("InfoBrush");
        DragRect.Fill = new SolidColorBrush(Color.FromArgb(0x11, 0x4D, 0xA3, 0xFF));
        DragRect.StrokeDashArray = new DoubleCollection { 4, 3 };
        DragRect.StrokeThickness = 1.5 / _zoom;
        DragRect.RadiusX = DragRect.RadiusY = 0;
    }

    /// <summary>
    /// Survey's text-tool creation preview: <c>2px dashed rgba(59,130,246,0.5)</c> over
    /// <c>rgba(59,130,246,0.05)</c> with a 2px corner radius (PDFViewer.jsx:31537-31543).
    /// DragRect is shared with crop / marquee, so <see cref="ResetDragRectStyle"/> undoes this.
    /// </summary>
    private void SetTextPreviewStyle()
    {
        DragRect.Stroke = new SolidColorBrush(Color.FromArgb(0x80, 0x3B, 0x82, 0xF6));
        DragRect.Fill = new SolidColorBrush(Color.FromArgb(0x0D, 0x3B, 0x82, 0xF6));
        DragRect.StrokeThickness = 2 / _zoom;
        // WPF dash units are multiples of StrokeThickness; CSS `2px dashed` draws ~2:2 px.
        DragRect.StrokeDashArray = new DoubleCollection { 1, 1 };
        DragRect.RadiusX = DragRect.RadiusY = 2 / _zoom;
    }

    /// <summary>Survey's text drag gate: 10 SCREEN px on either axis (PDFViewer.jsx:31502).</summary>
    private bool TextDragExceedsThreshold(Point pos) =>
        Math.Abs(pos.X - _dragStart.X) * _zoom > 10 || Math.Abs(pos.Y - _dragStart.Y) * _zoom > 10;

    private void EndMarquee(Point pos)
    {
        bool armed = _marqueeArmed;
        _marqueeSelecting = false;
        _marqueeArmed = false;
        HideDragRect();
        ResetDragRectStyle();
        HideLasso();
        Viewport.ReleaseMouseCapture();
        // Survey's release reads only the frozen snapshot, never the live keyboard
        // (useSVGInteraction.js:2717, :2782, :2804).
        bool shift = _marqueeShift;
        bool alt = _marqueeAlt;
        _marqueeShift = _marqueeAlt = false;
        if (!armed)
        {
            // Sub-threshold release is a click: Survey deselects unless Shift is held
            // (useSVGInteraction.js:2714-2722).
            if (!shift) Select(null);
            return;
        }
        var box = MarqueeSelection.RectFor(_marqueeStart, pos);
        MarqueeMode mode = _marqueeOverride ?? MarqueeSelection.ModeFor(_marqueeStart, pos);
        var hits = new List<UIElement>();
        if (_lassoSelect) hits = LassoHits(pos);
        else foreach (UIElement child in AnnotationCanvas.Children)
        {
            if (child is TextBox) continue;
            if (child is not FrameworkElement fe || fe.Tag is not AnnotationData) continue;
            Rect bounds = GetCanvasBounds(fe);
            if (!box.IntersectsWith(bounds)) continue;
            if (MarqueeSelection.Catches(box, bounds, mode, mode == MarqueeMode.Crossing ? CanvasGeometryOf(fe) : null))
                hits.Add(fe);
        }

        // Survey applies the result by modifier — Alt subtracts (and wins over Shift), Shift
        // unions, neither replaces (useSVGInteraction.js:2782-2828). An empty hit set is a
        // no-op under a modifier and a full clear without one.
        if (alt || shift)
        {
            if (hits.Count == 0) return;
            var next = SelectionList().ToList();
            foreach (UIElement hit in hits)
            {
                if (alt) next.Remove(hit);
                else if (!next.Contains(hit)) next.Add(hit);
            }
            if (next.Count == 0) Select(null);
            else if (next.Count == 1) Select(next[0]);
            else SelectMany(next);
            return;
        }
        if (hits.Count == 0) Select(null);
        else if (hits.Count == 1) Select(hits[0]);
        else SelectMany(hits);
    }

    /// <summary>
    /// The annotation's own outline in canvas space, widened by its stroke so an unfilled
    /// ring or a diagonal line is probed as the shape it draws, not as its bounding box.
    /// Null for elements with no vector geometry (text, images), which fall back to bounds.
    /// </summary>
    private static Geometry? CanvasGeometryOf(FrameworkElement fe)
    {
        if (fe is not Shape shape) return null;
        var (fill, stroke) = PaintedCanvasGeometry(shape);
        if (fill is null) return stroke ?? Geometry.Empty;
        if (stroke is null) return fill;
        return new CombinedGeometry(GeometryCombineMode.Union, fill, stroke);
    }

    private static (Geometry? Fill, Geometry? Stroke) PaintedCanvasGeometry(Shape shape)
    {
        if (shape.RenderedGeometry is not { } geo || geo.IsEmpty()) return (null, null);
        Geometry? fill = HasVisiblePaint(shape.Fill) ? ToCanvasSpace(shape, geo) : null;
        if (!HasVisiblePaint(shape.Stroke) || shape.StrokeThickness <= 0) return (fill, null);
        var pen = new Pen(Brushes.Black, shape.StrokeThickness)
        {
            DashCap = shape.StrokeDashCap, StartLineCap = shape.StrokeStartLineCap, EndLineCap = shape.StrokeEndLineCap,
            LineJoin = shape.StrokeLineJoin, MiterLimit = shape.StrokeMiterLimit,
        };
        if (shape.StrokeDashArray is { Count: > 0 } dashes)
            pen.DashStyle = new DashStyle(dashes, shape.StrokeDashOffset);
        var widened = geo.GetWidenedPathGeometry(pen, PaperInk.Tolerance, ToleranceType.Absolute);
        return (fill, ToCanvasSpace(shape, widened));
    }

    private static bool HasVisiblePaint(Brush? brush) =>
        brush is { Opacity: > 0 } && brush is not SolidColorBrush { Color.A: 0 }
        && (brush is not GradientBrush gradient || gradient.GradientStops.Any(stop => stop.Color.A > 0));

    /// <summary>Clones <paramref name="geo"/> with the element→canvas transform baked in.</summary>
    private static Geometry ToCanvasSpace(FrameworkElement fe, Geometry geo)
    {
        Matrix toCanvas;
        if (VisualTreeHelper.GetParent(fe) is Canvas parent)
        {
            GeneralTransform transform = fe.TransformToAncestor(parent);
            Point origin = transform.Transform(default);
            Vector x = transform.Transform(new Point(1, 0)) - origin;
            Vector y = transform.Transform(new Point(0, 1)) - origin;
            toCanvas = new Matrix(x.X, x.Y, y.X, y.Y, origin.X, origin.Y);
        }
        else
        {
            toCanvas = (fe.RenderTransform ?? Transform.Identity).Value;
            toCanvas.Translate(double.IsNaN(Canvas.GetLeft(fe)) ? 0 : Canvas.GetLeft(fe),
                double.IsNaN(Canvas.GetTop(fe)) ? 0 : Canvas.GetTop(fe));
        }
        Geometry clone = geo.Clone();
        clone.Transform = new MatrixTransform((geo.Transform ?? Transform.Identity).Value * toCanvas);
        return clone;
    }

    /// <summary>
    /// Survey's hover halo (SVGAnnotationLayer.jsx:3839-3840 and every shape branch): the
    /// hovered-but-unselected mark is traced in the selection ring colour at 0.4 opacity, using its OWN geometry
    /// and rotation rather than a bounding box, so a click's target is obvious before it lands.
    /// </summary>
    /// <returns>The annotation under the pointer, halo-suppressed or not, for the cursor.</returns>
    private UIElement? UpdateHoverHalo(Point pos)
    {
        // Survey paints the same glow from the pan-mode `pendingHover` path
        // (SVGAnnotationLayer.jsx:598-633): "one glow implementation serves both modes."
        bool hoverMode = _tool is EditorTool.Select or EditorTool.Pan || _spaceDown;
        UIElement? hovered = hoverMode && _activeHandle < 0 && !_dragging
            && !_marqueeSelecting && !_movingSelection && !_panning
            ? HitTestAnnotation(pos)
            : null;
        // A member of a multi-selection already carries its halo from UpdateSelectionHalos;
        // a single-selected mark shows its own overlay instead (SVGAnnotationLayer.jsx:3839-3840).
        // The raw hit still goes back to the caller — Survey's 'move' cursor is exactly the
        // selected case this suppresses.
        UIElement? hit = hovered;
        if (hovered is not null && _selection.Contains(hovered))
            hovered = null;
        if (hovered is not FrameworkElement fe)
        {
            HoverHalo.Visibility = Visibility.Collapsed;
            _haloKey = null;
            return hit;
        }
        // Moving the pointer across the same mark repaints nothing: the halo is rebuilt only
        // when the mark, its place, its shape or the zoom changed since the last frame.
        var key = HaloKey(fe);
        if (HoverHalo.Visibility == Visibility.Visible && Equals(key, _haloKey)) return hit;
        _haloKey = PaintHalo(HoverHalo, fe) ? key : null;
        if (_haloKey is null) HoverHalo.Visibility = Visibility.Collapsed;
        return hit;
    }

    private object? _haloKey;

    private object HaloKey(FrameworkElement fe) => (
        fe, _zoom, Canvas.GetLeft(fe), Canvas.GetTop(fe), fe.ActualWidth, fe.ActualHeight,
        fe.RenderTransform?.Value ?? Matrix.Identity, (fe as Shape)?.RenderedGeometry,
        (fe.Tag as AnnotationData)?.Thickness);

    /// <summary>
    /// Traces <paramref name="fe"/>'s own geometry (and rotation) into <paramref name="halo"/>
    /// with Survey's per-type halo weights. False when the mark has no vector outline to trace.
    /// </summary>
    private bool PaintHalo(Path halo, FrameworkElement fe)
    {
        if (fe.Tag is not AnnotationData meta || fe is CalloutAnnotation) return false;
        Geometry? geo = fe is Shape s && s.RenderedGeometry is { } rg && !rg.IsEmpty()
            ? ToCanvasSpace(fe, rg)
            : meta.Type == AnnotationData.TypeStep
                ? StepPinGeometry(fe)
                : null;
        if (geo is null) return false;

        double sw = meta.Thickness ?? (fe is Shape sh ? sh.StrokeThickness : 1);
        double inv = 1 / _zoom;

        // Lines and arrows: Survey's halo (SVGAnnotationLayer.jsx:6547-6585) is the shaft at
        // max(6, sw + 4) PLUS every head's outline at max(3, sw + 2), painted as ONE shape so
        // the two never stack into a darker seam. WinShot stroked the Path's geometry, and
        // the heads are fill-only figures, so the glow ran down the shaft and stopped short
        // of the head (Isaiah: "only the line part gets highlighted, not the circle").
        if (meta.Type is AnnotationData.TypeArrow or AnnotationData.TypeLine
            && fe is Path { Data: PathGeometry body } && body.Figures.Count > 0
            && LineHaloGeometry(body, sw) is { } lineHalo)
        {
            halo.Data = ToCanvasSpace(fe, lineHalo);
            halo.StrokeThickness = 0;
            halo.Fill = halo.Stroke;
            halo.Visibility = Visibility.Visible;
            return true;
        }
        bool ink = meta.Type is AnnotationData.TypeFreehand or AnnotationData.TypeHighlighter;
        halo.Data = geo;
        if (ink)
        {
            // Survey's filled-outline ink halo: a thin trace plus a 12% wash inside it.
            halo.StrokeThickness = Math.Max(1.25 * inv, Math.Min(2 * inv, sw + 0.5));
            halo.Fill = new SolidColorBrush(Color.FromArgb(0x1F, AnnotationStyle.SelectionRingColor.R, AnnotationStyle.SelectionRingColor.G, AnnotationStyle.SelectionRingColor.B));
        }
        else
        {
            // Counters hard-code 6; every other shape uses max(6, strokeWidth + 4).
            halo.StrokeThickness = meta.Type == AnnotationData.TypeStep ? 6 : Math.Max(6, sw + 4);
            halo.Fill = null;
        }
        halo.Visibility = Visibility.Visible;
        return true;
    }

    /// <summary>
    /// Survey drops the per-item dashed boxes in a multi-selection and gives every member the
    /// SAME blue glow the cursor hover paints — the union frame is the "this is a group"
    /// affordance (SVGAnnotationLayer.jsx:3826-3840). A single selection keeps its own overlay.
    /// </summary>
    private readonly List<Path> _selectionHalos = new();

    private void UpdateSelectionHalos()
    {
        if (HoverHalo is null) return;
        int wanted = _selection.Count > 1 ? _selection.Count : 0;
        while (_selectionHalos.Count < wanted)
        {
            var halo = new Path
            {
                Stroke = HoverHalo.Stroke,
                Opacity = HoverHalo.Opacity,
                Fill = null,
                StrokeLineJoin = PenLineJoin.Round,
                IsHitTestVisible = false,
                Visibility = Visibility.Collapsed,
            };
            // Directly beneath HoverHalo, i.e. still under the selection chrome and handles.
            InteractionCanvas.Children.Insert(
                InteractionCanvas.Children.IndexOf(HoverHalo), halo);
            _selectionHalos.Add(halo);
        }
        for (int i = 0; i < _selectionHalos.Count; i++)
        {
            bool painted = i < wanted
                && _selection[i] is FrameworkElement fe
                && AnnotationCanvas.Children.Contains(_selection[i])
                && PaintHalo(_selectionHalos[i], fe);
            if (!painted) _selectionHalos[i].Visibility = Visibility.Collapsed;
        }
    }

    /// <summary>
    /// The line / arrow hover halo in the mark's own space: figure 0 of the body is the shaft
    /// (AnnotationFactory.ArrowGeometry), every later figure a head. A solid triangle is its
    /// own three-point figure and grows by (sw + 2) / 2; the other heads are already their
    /// max(2, sw) outline, so one more pixel each side lands on the same band.
    /// </summary>
    private static Geometry? LineHaloGeometry(PathGeometry body, double sw)
    {
        static Pen Round(double w) => new(Brushes.Black, w)
        {
            StartLineCap = PenLineCap.Round,
            EndLineCap = PenLineCap.Round,
            LineJoin = PenLineJoin.Round,
        };
        PathFigure Stroked(PathFigure f)
        {
            var c = f.Clone();
            foreach (var seg in c.Segments) seg.IsStroked = true;
            return c;
        }

        var shaft = new PathGeometry();
        shaft.Figures.Add(Stroked(body.Figures[0]));
        Geometry halo = shaft.GetWidenedPathGeometry(Round(Math.Max(6, sw + 4)));
        for (int i = 1; i < body.Figures.Count; i++)
        {
            PathFigure fig = body.Figures[i];
            bool solidTriangle = fig.Segments.Count == 2 && fig.Segments.All(seg => seg is LineSegment);
            var head = new PathGeometry { FillRule = body.FillRule };
            var closedHead = Stroked(fig);
            closedHead.IsClosed = true;   // heads are stored open so their base is not stroked
            head.Figures.Add(closedHead);
            var grown = head.GetWidenedPathGeometry(Round(solidTriangle ? Math.Max(3, sw + 2) : 2));
            halo = Geometry.Combine(halo, grown, GeometryCombineMode.Union, null);
            halo = Geometry.Combine(halo, head, GeometryCombineMode.Union, null);
        }
        return halo;
    }

    /// <summary>The counter's pin outline in canvas space (its badge Grid holds the Path).</summary>
    private static Geometry? StepPinGeometry(FrameworkElement fe) =>
        fe is Grid badge && badge.Children.OfType<Path>().FirstOrDefault()?.Data is { } pin
            ? ToCanvasSpace(fe, pin)
            : null;

    private void EndMove()
    {
        if (_movingCalloutBox)
        {
            _movingCalloutBox = false;
            Viewport.ReleaseMouseCapture();
            if (_selected is CalloutAnnotation c && _calloutBoxBefore is CalloutLayout before)
            {
                // Survey: a drop that breaks the callout rules restores the pre-drag snapshot
                // whole rather than clamping the box into a legal spot. A safe drop is put
                // back through the connection rules the free drag skipped.
                bool safe = CalloutLayout.IsDropSafe(c.Layout, CalloutLayout.HandleRadius);
                var after = safe
                    ? CalloutLayout.FromParts(c.Layout.Tip, c.Layout.Knee, c.Layout.Box, c.Layout.Descender)
                    : before;
                ApplyCalloutLayout(c, after);
                if (safe && _moveTotal.Length >= 0.5)
                    Push(new EditorAction(
                        undo: () => ApplyCalloutLayout(c, before),
                        redo: () => ApplyCalloutLayout(c, after)), apply: false);
            }
            _calloutBoxBefore = null;
            _moveTotal = new Vector();
            UpdateSelectionVisual();
            return;
        }
        if (!_movingSelection) return;
        _movingSelection = false;
        HideSnapGuides();
        Viewport.ReleaseMouseCapture();
        if (_selected is not null)
        {
            var moved = SelectionList().ToArray();
            // Survey's commit gate is per-axis abs > 2 (useSVGInteraction.js:2850). Below it
            // the drag was applied live but is not a move, so put it back.
            if (Math.Abs(_moveTotal.X) <= 2 && Math.Abs(_moveTotal.Y) <= 2)
            {
                foreach (UIElement el in moved) MoveElement(el, -_moveTotal.X, -_moveTotal.Y);
                UpdateSelectionVisual();
            }
            else
            {
                // The page clamp already ran on every frame of the drag (rule 3), so what
                // was shown is what is saved: no snap on release.
                // Only a REAL move arms the double-click guard. Stamping it on every release
                // made the first click of a double-click block the second, so a counter, line
                // or arrow never reached its edit frame and text never reopened.
                _justDraggedAt = Environment.TickCount64;
                double dx = _moveTotal.X, dy = _moveTotal.Y;
                // The move was applied live during the drag, so record it without re-applying.
                Push(new EditorAction(
                    undo: () => { foreach (UIElement el in moved) MoveElement(el, -dx, -dy); },
                    redo: () => { foreach (UIElement el in moved) MoveElement(el, dx, dy); }), apply: false);
            }
        }
        _moveTotal = new Vector();
        foreach (UIElement el in SelectionList())
            RefreshHighlighterFill(el);
    }

    private void RefreshHighlighterFill(UIElement? el)
    {
        if (el is Path ink && ink.Tag is AnnotationData meta &&
            meta.Type == AnnotationData.TypeHighlighter &&
            meta.Color is string hex && TryParseColor(hex, out var color))
            RefreshHighlighterFill(ink, color);
    }

    /// <summary>
    /// Repaints one highlighter multiplied against everything painted below it. Survey's
    /// mix-blend-mode:multiply blends against the page AND every earlier sibling in the same
    /// SVG (svgAnnotationRenderers.jsx:272), not just the screenshot.
    /// </summary>
    private void RefreshHighlighterFill(Path ink, Color color)
    {
        // Ink geometry uses screenshot coordinates. Render only its rounded pixel
        // box, so a small highlight on a tall capture still samples a small region.
        Rect bounds = ink.Data?.Bounds ?? Rect.Empty;
        if (bounds.IsEmpty) return;
        var region = new Rect(new Point(Math.Floor(bounds.Left), Math.Floor(bounds.Top)),
            new Point(Math.Ceiling(bounds.Right) + 1, Math.Ceiling(bounds.Bottom) + 1));
        using var backdrop = HighlighterBlend.BackdropUnder(
            CanvasHost, BaseTiles, AnnotationCanvas, ink, region, SourceBounds);
        HighlighterBlend.ApplyLiveFill(ink, backdrop, color, region.Location);
    }

    /// <summary>
    /// The in-flight highlighter's stroke paint. Survey's drag preview already carries
    /// mixBlendMode:'multiply' at the colour the commit will use
    /// (SVGAnnotationLayer.jsx:5028-5039), and that blend sees the page AND every earlier
    /// sibling - so the preview has to multiply against the SAME backdrop the commit does
    /// (BackdropUnder), not the bare screenshot. Otherwise a stroke drawn over an existing
    /// annotation visibly changes on release. Composited once here, at pointer-down; growing
    /// the stroke only re-clips the finished brush.
    /// </summary>
    private Brush HighlighterPreviewBrush()
    {
        // The stroke is not on the canvas yet, so nothing is hidden: this renders the page
        // plus every committed annotation, which is exactly what the new ink will sit on.
        var visible = new Rect(Viewport.TranslatePoint(new Point(), AnnotationCanvas),
            Viewport.TranslatePoint(new Point(Viewport.ActualWidth, Viewport.ActualHeight), AnnotationCanvas));
        visible.Inflate(AnnotationMargin, AnnotationMargin);
        using var backdrop = HighlighterBlend.BackdropUnder(
            CanvasHost, BaseTiles, AnnotationCanvas, target: null, _canvasBounds, SourceBounds);
        return HighlighterBlend.PreviewBrush(backdrop, AnnotationStyle.HighlighterColor, _canvasBounds, visible);
    }

    /// <summary>
    /// Rebuilds every highlighter's multiply fill, bottom-up, so a change to anything under
    /// one is reflected the way Survey's SVG blend is. Free when the canvas holds no
    /// highlighter; otherwise one canvas render each, and only on an undoable mutation.
    /// ponytail: refreshes all of them instead of intersect-testing - the count is tiny.
    /// </summary>
    private void RefreshHighlighters()
    {
        if (AnnotationCanvas is null) return;
        var children = AnnotationCanvas.Children.Cast<UIElement>().ToList();
        if (!children.Any(HighlighterBlend.IsHighlighter)) return;
        foreach (UIElement el in children)
            RefreshHighlighterFill(el);
    }

    private void AbortMove()
    {
        if (_movingCalloutBox || _movingSelection) QueueCanvasBoundsRefresh();
        if (_movingCalloutBox)
        {
            _movingCalloutBox = false;
            if (_selected is CalloutAnnotation c && _calloutBoxBefore is CalloutLayout before)
                ApplyCalloutLayout(c, before);
            _calloutBoxBefore = null;
            _moveTotal = new Vector();
            UpdateSelectionVisual();
            return;
        }
        if (!_movingSelection) return;
        _movingSelection = false;
        HideSnapGuides();
        if (_selected is not null && (_moveTotal.X != 0 || _moveTotal.Y != 0))
        {
            foreach (UIElement el in SelectionList())
                MoveElement(el, -_moveTotal.X, -_moveTotal.Y);
        }
        _moveTotal = new Vector();
        UpdateSelectionVisual();
    }

    /// <summary>
    /// Survey shows the glow when a callout is hovered while unselected, or selected as part
    /// of a multi-selection (SVGAnnotationLayer.jsx:3416).
    /// </summary>
    private void UpdateCalloutHover(Point pos)
    {
        if (!AnnotationCanvas.Children.OfType<CalloutAnnotation>().Any()) return;
        var hovered = _tool == EditorTool.Select && _activeHandle < 0 && !_dragging && !_marqueeSelecting
            ? HitTestAnnotation(pos) as CalloutAnnotation
            : null;
        foreach (UIElement child in AnnotationCanvas.Children)
        {
            if (child is not CalloutAnnotation c) continue;
            bool selected = ReferenceEquals(c, _selected) || _selection.Contains(c);
            c.ShowGlow = selected
                ? _selection.Count > 1
                : ReferenceEquals(c, hovered);
        }
    }

    private static bool CalloutBoxContains(CalloutAnnotation callout, Point pos)
    {
        Vector off = ElementOffset(callout);
        var b = callout.Layout.RenderBox;
        b.Offset(off.X, off.Y);
        return b.Contains(pos);
    }

    /// <summary>
    /// Live text-box drag. Survey moves the box freely while the pointer is down (no
    /// re-routing), then accepts or rolls the whole callout back on release.
    /// </summary>
    private void NudgeCalloutBox(CalloutAnnotation callout, double dx, double dy)
    {
        var l = callout.Layout;
        ApplyCalloutLayout(callout, CalloutLayout.Raw(l.Tip, l.Knee,
            new Rect(l.Box.X + dx, l.Box.Y + dy, l.Box.Width, l.Box.Height), l.Descender));
    }

    private void ApplyCalloutLayout(CalloutAnnotation callout, CalloutLayout layout)
    {
        if (callout.Tag is not AnnotationData meta) return;
        // A re-layout must not rewrite the text: mid-edit the label already carries what the
        // open editor shows, while meta.Text is still the pre-edit string until the commit.
        ApplyCalloutMeta(callout, layout, meta, callout.Text);
        callout.Tag = CalloutDataFrom(callout.Layout, meta);
    }

    /// <summary>
    /// Rebuilds a callout's AnnotationData for a new layout while carrying over every style
    /// field the geometry patch does not own - Survey's `{ ...c, ...patch }` spread.
    /// </summary>
    private static AnnotationData CalloutDataFrom(CalloutLayout layout, AnnotationData meta)
    {
        var (head, _) = AnnotationStyle.HeadsFrom(meta);
        var stroke = meta.Color is string hex && TryParseColor(hex, out var sc) ? sc : Colors.White;
        var data = AnnotationData.ForCallout(layout, meta.Text ?? "", stroke,
            AnnotationStyle.FillColorFrom(meta, stroke), meta.Thickness ?? 2, head,
            AnnotationStyle.LineStyleFrom(meta), meta.FontSize ?? CalloutLayout.DefaultFontSize,
            meta.FontFamily, CalloutFontColor(meta));
        data.Tx = meta.Tx;
        data.Ty = meta.Ty;
        data.Bold = meta.Bold;
        data.Italic = meta.Italic;
        data.Underline = meta.Underline;
        data.Strike = meta.Strike;
        data.Align = meta.Align;
        data.VerticalAlign = meta.VerticalAlign;
        return data;
    }

    private IReadOnlyList<UIElement> SelectionList()
    {
        if (_selection.Count > 0) return _selection;
        if (_selected is null) return Array.Empty<UIElement>();
        return new[] { _selected };
    }

    private void Select(UIElement? element)
    {
        if (!ReferenceEquals(_selected, element)) _focusedPolyVertex = -1;
        // Selecting a different element (or deselecting) ends any in-progress opacity drag,
        // committing it as one undo entry before the selection moves on.
        if (_opacityElement is not null && !ReferenceEquals(_opacityElement, element))
            CommitOpacityGesture();
        // Same rule for a counter re-numbering run: moving off the badge is what ends it.
        if (_stepRetypeElement is not null && !ReferenceEquals(_stepRetypeElement, element))
            CommitStepRetype();
        LeaveBboxEditMode(element);
        _selection.Clear();
        _selected = element;
        if (element is not null)
            _selection.Add(element);
        UpdateSelectionVisual();
        if (IsLoaded)
        {
            SyncChromeFromSelection();
            UpdateContextPanels();
        }
    }

    /// <summary>
    /// Drops bbox edit mode when the selection moves off its target, stamping Survey's 300 ms
    /// re-entry cooldown so the dismissing click cannot immediately reopen it.
    /// </summary>
    private void LeaveBboxEditMode(UIElement? nextSelection)
    {
        if (_bboxEditTarget is null || ReferenceEquals(_bboxEditTarget, nextSelection)) return;
        _bboxEditTarget = null;
        _editModeLeftAt = Environment.TickCount64;
    }

    private void SelectMany(IReadOnlyList<UIElement> elements)
    {
        _focusedPolyVertex = -1;
        if (_opacityElement is not null)
            CommitOpacityGesture();
        LeaveBboxEditMode(null);
        _selection.Clear();
        foreach (UIElement el in elements)
            if (!_selection.Contains(el))
                _selection.Add(el);
        _selected = _selection.Count > 0 ? _selection[^1] : null;
        UpdateSelectionVisual();
        if (IsLoaded)
        {
            SyncChromeFromSelection();
            UpdateContextPanels();
        }
    }

    private void ToggleSelection(UIElement element)
    {
        _focusedPolyVertex = -1;
        if (_opacityElement is not null && !ReferenceEquals(_opacityElement, element))
            CommitOpacityGesture();
        if (_selection.Contains(element))
        {
            _selection.Remove(element);
            _selected = _selection.Count > 0 ? _selection[^1] : null;
        }
        else
        {
            _selection.Add(element);
            _selected = element;
        }
        UpdateSelectionVisual();
        if (IsLoaded)
        {
            SyncChromeFromSelection();
            UpdateContextPanels();
        }
    }

    private void UpdateSelectionVisual()
    {
        QueueQuickBarUpdate();
        // Survey's halo is hovered-AND-unselected, so any selection change clears it; the next
        // pointer move re-derives it.
        if (HoverHalo is not null) HoverHalo.Visibility = Visibility.Collapsed;
        UpdateSelectionHalos();
        // Survey hides the SVG selection chrome for the object whose text editor is open, but
        // KEEPS it selected — `if (isBeingEditedNow && editIsBorderFlush) return null`
        // (SVGAnnotationLayer.jsx:5100-5101) and isSelectTool goes false for a live callout
        // editor (:665-668). Dropping the selection instead is what greyed out the Aa button
        // and emptied the format strip the moment an edit was committed.
        if (_activeText is not null)
        {
            SelectionRect.Visibility = Visibility.Collapsed;
            HideHandles();
            return;
        }
        // The crop-adjust overlay owns the handles while a pending crop is being fine-tuned;
        // don't let the selection refresh stomp it.
        if (_adjustingCrop || (_handleKind == HandleKind.Crop && _pendingCrop is not null))
        {
            SelectionRect.Visibility = Visibility.Collapsed;
            UpdateCropAdjustHandles();
            return;
        }
        // Survey's group union frame is the same overlay at strokeOpacity 0.6, a deliberate
        // contrast with the opaque single-selection frame (SVGAnnotationLayer.jsx:5875-5891).
        SelectionRect.Opacity = _selection.Count > 1 ? 0.6 : 1.0;
        if (_selection.Count > 1)
        {
            Rect union = Rect.Empty;
            foreach (UIElement el in _selection)
            {
                if (!AnnotationCanvas.Children.Contains(el)) continue;
                Rect bEl = GetCanvasBounds(el);
                union = union.IsEmpty ? bEl : Rect.Union(union, bEl);
            }
            if (union.IsEmpty)
            {
                SelectionRect.Visibility = Visibility.Collapsed;
                HideHandles();
                return;
            }
            // Survey's overlay padding is 2 page units, so it scales with zoom like the mark.
            // While the group turns, its frame turns rigidly with it (Survey groupRotate).
            Rect frame = _groupRotating ? _groupRotateBox : union;
            frame.Inflate(GroupFramePadding, GroupFramePadding);
            Canvas.SetLeft(SelectionRect, frame.X);
            Canvas.SetTop(SelectionRect, frame.Y);
            SelectionRect.Width = frame.Width;
            SelectionRect.Height = frame.Height;
            SelectionRect.RenderTransform = _groupRotating && _groupDelta != 0
                ? new RotateTransform(_groupDelta, frame.Width / 2, frame.Height / 2)
                : Transform.Identity;
            SelectionRect.Visibility = Visibility.Visible;
            // Survey (2026-10-22): the group frame carries its eight resize grabbers when
            // every member can take a resize; otherwise it stays move-only.
            if (GroupCanResize()) LayoutGroupHandles(union);
            else HideHandles();
            return;
        }
        if (_selected is null || !AnnotationCanvas.Children.Contains(_selected))
        {
            SelectionRect.Visibility = Visibility.Collapsed;
            HideHandles();
            return;
        }
        if (_selected is CalloutAnnotation callout)
        {
            SelectionRect.Visibility = Visibility.Collapsed;
            UpdateSelectionHandles();
            _ = callout;
            return;
        }
        // Drawn in the annotation's UNROTATED box and turned by the same angle, so the frame
        // hugs a rotated mark instead of ballooning out to its axis-aligned bounds.
        double selAngle = _selected is FrameworkElement selFe ? AnnotationTransform.AngleOf(selFe) : 0;
        Rect b = _selected is FrameworkElement boxFe
            ? UnrotatedCanvasBounds(boxFe)
            : GetCanvasBounds(_selected);
        if (b.IsEmpty || (b.Width < 0.01 && b.Height < 0.01))
        {
            SelectionRect.Visibility = Visibility.Collapsed;
            HideHandles();
            return;
        }
        // Survey isBorderFlush (SVGAnnotationLayer.jsx:5469-5470, :5659-5660): rect and text
        // render NO dashed frame — their handles sit on the shape's own stroke — while every
        // other type keeps the 2-unit padding so the handles land ON the dashes.
        string? selType = (_selected as FrameworkElement)?.Tag is AnnotationData sd ? sd.Type : null;
        bool borderFlush = selType is AnnotationData.TypeRectangle or AnnotationData.TypeText;
        double pad = borderFlush ? 0 : 2;
        b.Inflate(pad, pad);
        Canvas.SetLeft(SelectionRect, b.X);
        Canvas.SetTop(SelectionRect, b.Y);
        SelectionRect.Width = b.Width;
        SelectionRect.Height = b.Height;
        SelectionRect.RenderTransform = selAngle == 0
            ? Transform.Identity
            : new RotateTransform(selAngle, b.Width / 2, b.Height / 2);
        // Survey draws no box around a line, arrow or curve — the two endpoint handles ARE
        // the selection. A dashed rectangle around a diagonal line just looked like a hit box.
        // A selected counter is the same: one dot on the nubbin tip and nothing else
        // (SVGAnnotationLayer.jsx:5106-5164).
        bool lineLike = !ReferenceEquals(_bboxEditTarget, _selected)
            && selType is AnnotationData.TypeLine or AnnotationData.TypeArrow
                or AnnotationData.TypeCurvedArrow or AnnotationData.TypeStep;
        // borderFlush carries no edit-mode guard: Survey hides the rect/text box unconditionally.
        SelectionRect.Visibility = lineLike || borderFlush ? Visibility.Collapsed : Visibility.Visible;

        UpdateSelectionHandles();
        bool locked = _selection.Count <= 1
            && (_selected as FrameworkElement)?.Tag is AnnotationData { Locked: true };
        PlaceLockBadge(locked ? b : null, selAngle);
    }

    /// <summary>Bounds of an annotation in canvas coordinates, including its own render transform.</summary>
    private Rect GetCanvasBounds(UIElement element)
    {
        Rect bounds = VisualTreeHelper.GetDescendantBounds(element);
        if (bounds.IsEmpty) bounds = new Rect(element.RenderSize);
        return element.TransformToAncestor(AnnotationCanvas).TransformBounds(bounds);
    }


    /// <summary>
    /// Which end of the drag the head lands on. Two inputs, both of which flip it: the
    /// "Inverse arrow direction" preference, and Alt held for one arrow.
    /// </summary>
    private (Point Tail, Point Head) ArrowEnds(Point from, Point to) =>
        AnnotationFactory.ArrowEnds(from, to,
            _settings.Current.InverseArrowDirection,
            (Keyboard.Modifiers & ModifierKeys.Alt) != 0);

    // The loupe window, in source pixels, and how big it is drawn on screen. Odd, so there
    // is a true centre cell for the pixel actually under the cursor.
    private const int LoupePixels = 15;
    private const double LoupeScreenSize = 132;

    /// <summary>
    /// The magnified pixel grid, pointed at the source bitmap instead of the screen. The
    /// eyedropper without it is a one-pixel guess: at fit-to-view zoom a single source pixel
    /// is a fraction of a screen pixel, so the swatch alone could not say WHICH pixel.
    /// </summary>
    private void UpdateEyedropperLoupe(Point pos)
    {
        int cx = (int)Math.Floor(pos.X), cy = (int)Math.Floor(pos.Y);
        if (cx < 0 || cy < 0 || cx >= _source.Width || cy >= _source.Height)
        {
            EyedropLoupe.Visibility = Visibility.Collapsed;
            return;
        }

        int side = Math.Min(LoupePixels, Math.Min(_source.Width, _source.Height));
        int half = side / 2;
        // Near an edge the window slides rather than padding, so the grid is always full.
        int ox = Math.Clamp(cx - half, 0, _source.Width - side);
        int oy = Math.Clamp(cy - half, 0, _source.Height - side);

        BitmapSource tile;
        try
        {
            using SD.Bitmap crop = CaptureService.Crop(_source, new SD.Rectangle(ox, oy, side, side));
            tile = CaptureService.ToBitmapSource(crop);
        }
        catch (Exception ex)
        {
            Log.Error("Eyedropper loupe crop failed", ex);
            EyedropLoupe.Visibility = Visibility.Collapsed;
            return;
        }

        // Everything inside the loupe is sized in SCREEN pixels, so the whole thing is
        // scaled by 1/zoom and stays the same size however far the canvas is zoomed.
        double scale = 1 / _zoom;
        double cell = LoupeScreenSize / side;

        if (EyedropLoupe.Children.Count == 0)
            BuildEyedropperLoupe();

        var image = (Image)EyedropLoupe.Children[0];
        var target = (System.Windows.Shapes.Rectangle)EyedropLoupe.Children[1];
        image.Source = tile;
        image.Width = LoupeScreenSize;
        image.Height = LoupeScreenSize;
        target.Width = cell;
        target.Height = cell;
        target.StrokeThickness = 1.5;
        Canvas.SetLeft(target, (cx - ox) * cell);
        Canvas.SetTop(target, (cy - oy) * cell);

        // Above-right of the cursor by default, flipping when that would run off the image.
        double gap = 14 * scale;
        double sizeContent = LoupeScreenSize * scale;
        double left = pos.X + gap;
        double top = pos.Y - gap - sizeContent;
        if (left + sizeContent > _source.Width) left = pos.X - gap - sizeContent;
        if (top < 0) top = pos.Y + gap;

        EyedropLoupe.RenderTransform = new ScaleTransform(scale, scale);
        EyedropLoupe.RenderTransformOrigin = new Point(0, 0);
        Canvas.SetLeft(EyedropLoupe, left);
        Canvas.SetTop(EyedropLoupe, top);
        EyedropLoupe.Visibility = Visibility.Visible;
    }

    private void BuildEyedropperLoupe()
    {
        var image = new Image { Stretch = Stretch.Fill };
        RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.NearestNeighbor);
        RenderOptions.SetEdgeMode(image, EdgeMode.Aliased);
        EyedropLoupe.Children.Add(image);

        EyedropLoupe.Children.Add(new System.Windows.Shapes.Rectangle
        {
            Stroke = (Brush)FindResource("InfoBrush"),
            StrokeThickness = 1.5,
            Fill = null,
        });

        // A single white ring vanishes over a light region of the picture. Same pairing the
        // selector's loupe frame uses: a dark outer border with a light hairline inside it,
        // so the loupe reads against any content.
        EyedropLoupe.Children.Add(new System.Windows.Shapes.Rectangle
        {
            Width = LoupeScreenSize,
            Height = LoupeScreenSize,
            RadiusX = 6,
            RadiusY = 6,
            Stroke = (Brush)FindResource("GuideStrokeShadowBrush"),
            StrokeThickness = 3,
            Fill = null,
            IsHitTestVisible = false,
        });

        EyedropLoupe.Children.Add(new System.Windows.Shapes.Rectangle
        {
            Width = LoupeScreenSize,
            Height = LoupeScreenSize,
            RadiusX = 6,
            RadiusY = 6,
            Stroke = Brushes.White,
            StrokeThickness = 1.5,
            Fill = null,
            IsHitTestVisible = false,
        });
    }

}
