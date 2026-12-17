using System.Windows;
using System.Windows.Media;

namespace WinShot.Editor;

// Keep erasures editable after resize, recolor, duplicate, undo and project reload.
// A resize scales both the gesture and its circular nib (which can become elliptical).
internal sealed record InkCut(double[][] Points, double Width, double Height)
{
    public static InkCut Capture(IEnumerable<Point> samples, double diameter) =>
        new(samples.Select(p => new[] { p.X, p.Y }).ToArray(), diameter, diameter);

    public InkCut Transform(Matrix m) => new(Points.Select(p =>
        new[] { p[0] * m.M11 + m.OffsetX, p[1] * m.M22 + m.OffsetY }).ToArray(),
        Width * Math.Abs(m.M11), Height * Math.Abs(m.M22));
}

/// <summary>
/// Survey paper-ink: a CONSTANT-radius swept disk built from a centerline with
/// round caps/joins (paperAnnotationGeometry.js:1537-1556 createInkAnnotation ->
/// sweptDiskPolygon(points, Math.max(0.5, width/2))). Live and committed ink
/// use the same curved centerline and constant width.
/// Survey unions the swept disks into non-overlapping rings before painting them
/// evenodd, so a self-crossing stroke is SOLID; WPF's widen output is consistently
/// wound, so Nonzero is that union and forcing EvenOdd would punch holes at every
/// self-crossing instead.
/// </summary>
internal static class PaperInk
{
    /// <summary>Survey live coalescing distance while the pointer is down.</summary>
    public const double LiveMinDistance = 0.2;

    /// <summary>Survey compact distance applied when the stroke is committed.</summary>
    public const double CompactMinDistance = 0.35;

    /// <summary>
    /// Survey compactPoints (paperAnnotationGeometry.js:74-95): drop samples closer
    /// than <paramref name="minDistance"/> to the last kept one, then force-append the
    /// TRUE final sample so the stroke always terminates where the user released.
    /// </summary>
    public static List<Point> Compact(IEnumerable<Point> raw, double minDistance = CompactMinDistance)
    {
        var src = raw as IList<Point> ?? raw.ToList();
        var pts = new List<Point>();
        foreach (var p in src)
        {
            if (pts.Count == 0 || (p - pts[^1]).Length >= minDistance)
                pts.Add(p);
        }
        if (pts.Count > 0 && src.Count > 1 && src[^1] != pts[^1])
            pts.Add(src[^1]);
        return pts;
    }

    /// <summary>
    /// Flattening / boolean tolerance, in ABSOLUTE canvas units. Survey's round caps and joins
    /// are ALWAYS an 18-facet semicircle at every stroke width - sweptDiskSemicircleSteps falls
    /// through to DEFAULT_ARC_STEPS = 18 unless the caller passes arcSteps/curveTolerance, and
    /// neither createInkAnnotation nor eraseAnnotations does (paperAnnotationGeometry.js:5,
    /// :468-487, :1537-1555, :2367-2380), so Survey's chord error is r*(1-cos(pi/36)) and its
    /// facet count never depends on the width. WPF instead takes a max chord error, and its
    /// default (Geometry.StandardFlatteningTolerance = 0.25, also absolute) makes the facet
    /// count COLLAPSE as the stroke thins: a 1px capsule flattened to 7 vertices - a triangular
    /// "round" cap losing 16% of its area - while a 30px one kept 35. That bit every path that
    /// turns ink into a fixed polygon: erasing, moving, culling and the overlap tests.
    /// One absolute value covers every width here: ~0.0076 canvas units is under 1/100 of the
    /// THINNEST stroke WinShot draws, so the chord error is sub-pixel at any width and any zoom,
    /// where WPF's 0.25 was a quarter of a whole 1px stroke. Width-scaling it to Survey's exact
    /// r*(1-cos(pi/36)) would buy no visible accuracy and would mean choosing between the ink's
    /// width and the eraser's on every boolean.
    /// </summary>
    public static readonly double Tolerance = 0.5 * (1 - Math.Cos(Math.PI / 18));

    // A span touches only four samples. When the pointer moves, the previous endpoint
    // becomes an interior knot, so only the last two existing spans can change.
    internal sealed class LiveStroke(Point start)
    {
        public List<Point> Points { get; } = [start];
        public PathGeometry Geometry { get; } = Centerline([start]);

        public void Append(IReadOnlyList<Point> samples)
        {
            int previous = Points.Count;
            foreach (var p in samples)
                if ((p - Points[^1]).Length >= CompactMinDistance)
                    Points.Add(p);
            if (Points.Count != previous)
                UpdateTail(Geometry.Figures[0], Points, Math.Max(0, previous - 3));
        }
    }

    internal static PathGeometry Centerline(IReadOnlyList<Point> points)
    {
        if (points.Count == 0) return new PathGeometry();
        var figure = new PathFigure { StartPoint = points[0], IsFilled = false };
        UpdateTail(figure, points, 0);
        return new PathGeometry([figure]);
    }

    private static void UpdateTail(PathFigure figure, IReadOnlyList<Point> points, int first)
    {
        while (figure.Segments.Count > first)
            figure.Segments.RemoveAt(figure.Segments.Count - 1);
        if (points.Count == 1)
            figure.Segments.Add(new LineSegment(points[0], true)); // round-cap dot on press

        // A light three-point filter damps digitizer stair steps. Keep the endpoints and
        // deliberate corners fixed. Limit displacement so sparse arcs stay on the pointer.
        Point Knot(int i)
        {
            Point p = points[i];
            if (i == 0 || i == points.Count - 1) return p;
            Vector a = p - points[i - 1], b = points[i + 1] - p;
            double u = a.Length, v = b.Length;
            if (u == 0 || v == 0 || (Math.Min(u, v) >= 2 && a * b <= 0.2 * u * v))
                return p;
            Vector shift = (b * u - a * v) / (u + v);
            return p + shift * (0.5 / Math.Max(1, shift.Length * 2));
        }

        // Bisect adjacent unit directions. Shorten both handles to the shorter chord
        // at uneven packet spacing, and break the tangent at intentional sharp turns.
        static Vector Handle(Vector incoming, Vector outgoing, Vector chord)
        {
            double u = incoming.Length, v = outgoing.Length;
            if (u == 0 || v == 0 || incoming * outgoing <= 0.2 * u * v)
                return chord / 3;
            return (incoming / u + outgoing / v) * (Math.Min(u, v) / 6);
        }

        for (int i = first; i + 1 < points.Count; i++)
        {
            Point a = Knot(i), b = Knot(i + 1);
            Vector d = b - a;
            Vector left = i == 0 ? d / 3 : Handle(a - Knot(i - 1), d, d);
            Vector right = i + 2 == points.Count ? d / 3 : Handle(d, Knot(i + 2) - b, d);
            figure.Segments.Add(new BezierSegment(a + left, b - right, b, true));
        }
    }

    /// <summary>
    /// <paramref name="aspect"/> is the pen's height:width ratio (1 = Survey's round disk).
    /// A non-uniform resize scales an SVG path's stroke with its geometry, so the swept pen
    /// becomes an ELLIPSE; reproduce that by sweeping a round pen along y-compressed points
    /// and stretching the result back, which is the same affine WPF's widen cannot take.
    /// </summary>
    public static PathGeometry Outline(IEnumerable<Point> raw, double width, double? minDistance = null,
        double aspect = 1) => Sweep(raw, Math.Max(1, width), minDistance ?? CompactMinDistance, aspect, smooth: true);

    internal static Geometry Restore(IEnumerable<Point> points, double width, double aspect,
        InkCut[]? cuts, double scale)
    {
        // Fit the spline in the original pen frame so shrinking a drawing never
        // re-filters its samples or changes which knots count as corners.
        if (!double.IsFinite(scale) || scale <= 0) scale = 1;
        if (!double.IsFinite(aspect) || aspect <= 0) aspect = 1;
        double sy = scale * aspect;
        var original = points.Select(p => new Point(p.X / scale, p.Y / sy));
        // The one-pixel minimum applies to the drawing tool, not to the inverse
        // transform. A 1px restyle after a 4x enlargement needs a 0.25px source nib.
        Geometry ink = Sweep(original, width > 0 ? width / scale : 1, double.Epsilon, 1, smooth: true);
        if (scale != 1 || sy != 1) ink.Transform = new ScaleTransform(scale, sy);
        if (cuts == null) return ink;
        foreach (var cut in cuts)
        {
            if (cut is not { Width: > 0, Height: > 0, Points.Length: > 0 } ||
                cut.Points.Any(p => p is not { Length: >= 2 }))
                throw new System.IO.InvalidDataException("Invalid ink erasure.");
            var gesture = cut.Points.Select(p => new Point(p[0], p[1])).ToArray();
            if (cut.Width == cut.Height && cut.Width >= 1)
                ink = SubtractStroke(ink, gesture, cut.Width);
            else
            {
                var mask = Sweep(gesture, cut.Width, double.Epsilon, cut.Height / cut.Width, smooth: false);
                ink = Subtract(ink, mask) ?? ink;
            }
            ink = CullSlivers(ink, width);
        }
        return ink;
    }

    private static PathGeometry Sweep(IEnumerable<Point> raw, double w, double minDistance,
        double aspect, bool smooth)
    {
        var pts = Compact(raw, minDistance);
        // Compaction runs in WORLD space first, so a stretched stroke keeps the same samples
        // it was committed with instead of re-thinning them in the squashed frame.
        double a = double.IsFinite(aspect) && aspect > 0 ? aspect : 1;
        if (a != 1)
        {
            for (int i = 0; i < pts.Count; i++) pts[i] = new Point(pts[i].X, pts[i].Y / a);
            var stretched = Sweep(pts, w, double.Epsilon, 1, smooth);
            stretched.Transform = new ScaleTransform(1, a);
            return stretched;
        }
        if (pts.Count == 0)
            return new PathGeometry();
        if (pts.Count == 1)
            return EllipseAt(pts[0], w / 2);

        // The eraser must follow its exact polygonal sweep, including split retries.
        var centerline = smooth ? Centerline(pts) : new PathGeometry([
            new PathFigure(pts[0], [new PolyLineSegment(pts.Skip(1), true)], false) { IsFilled = false }
        ]);

        var pen = new Pen(Brushes.Black, w)
        {
            StartLineCap = PenLineCap.Round,
            EndLineCap = PenLineCap.Round,
            LineJoin = PenLineJoin.Round,
            MiterLimit = 8,
        };
        try
        {
            return centerline.GetWidenedPathGeometry(pen, Tolerance, ToleranceType.Absolute);
        }
        catch (InvalidOperationException)
        {
            return EllipseAt(pts[0], w / 2);
        }
    }

    /// <summary>
    /// Survey eraseAnnotations (paperAnnotationGeometry.js:2367-2375) gives the eraser polyline
    /// its OWN radius-relative sample distance - max(MIN_VALUE, min(0.1, radius*0.1)) - and
    /// passes it to sweptDiskPolygonRecords AND to the centerline compaction. 0.35 is the INK
    /// commit distance (createInkAnnotation :1539) and never applies to an eraser gesture;
    /// reusing it here thinned the eraser's samples ~2:1 against the live 0.2 sampler, so the
    /// same pointer path produced a different swept polygon than Survey's.
    /// </summary>
    public static PathGeometry EraserStroke(IEnumerable<Point> raw, double diameter)
    {
        double d = Math.Max(1, diameter);
        return Sweep(raw, d, Math.Max(double.Epsilon, Math.Min(0.1, d / 2 * 0.1)), 1, smooth: false);
    }

    /// <summary>
    /// One classified cut. Survey's subtractPolygonPart returns
    /// <c>{status:'failed', stage:'intersection'|'subtraction'|'containment'}</c> and never a
    /// silent result (paperAnnotationGeometry.js:2241-2296), so this returns NULL for "the
    /// clipper failed, the answer is unknown" and a (possibly empty) geometry otherwise.
    /// The old code mapped both failure modes onto a value: a throw returned the UNCUT ink
    /// (so the eraser left the stroke whole where it passed) and a null Combine returned
    /// Geometry.Empty, which callers read as "fully erased" and used to DELETE the stroke.
    /// </summary>
    public static Geometry? Subtract(Geometry ink, Geometry cut)
    {
        Geometry? result;
        try
        {
            result = Geometry.Combine(
                ink, cut, GeometryCombineMode.Exclude, Transform.Identity, Tolerance, ToleranceType.Absolute);
        }
        catch (Exception)
        {
            // Survey's bare `catch` around diff(): any clipper blow-up is a failed cut, not a
            // crash. A narrower catch here escaped into the pointer-move handler.
            return null;
        }
        if (result is null) return null;

        // Survey's subtractionStayedInsideSubject postcondition (:1627-1720): a difference that
        // leaves the subject is a clipper artefact, so reject it rather than paint it. Bounds is
        // the half that catches the eraser-shaped streak; Survey's extra edge-interval audit
        // exists for martinez needles, which WPF's widen path does not emit.
        if (!result.IsEmpty())
        {
            Rect r = result.Bounds, s = ink.Bounds;
            double eps = Math.Max(1e-9, s.Width + s.Height) * 1e-9 + Tolerance;
            if (r.Left < s.Left - eps || r.Top < s.Top - eps ||
                r.Right > s.Right + eps || r.Bottom > s.Bottom + eps)
                return null;
        }
        return result;
    }

    /// <summary>
    /// Cut one whole eraser gesture out of <paramref name="ink"/>, retrying failures through
    /// smaller pieces the way Survey's subtractPolygonRecord re-attempts a rejected merged
    /// branch through the record's children (paperAnnotationGeometry.js:2298-2333, :536-580).
    /// The set identity that makes this legal is Survey's own (:525-535): for C = C1 u C2,
    /// <c>S \ C == (S \ C1) \ C2</c>. WinShot's record is the eraser polyline, so "children"
    /// is that polyline split in half. A piece that still fails at the recursion floor is
    /// Survey's failed leaf: leave the ink UNCHANGED there - never delete on a failed cut.
    /// </summary>
    public static Geometry SubtractStroke(Geometry ink, IReadOnlyList<Point> gesture, double diameter, int depth = 4)
    {
        if (ink is null || ink.IsEmpty() || gesture.Count == 0) return ink ?? Geometry.Empty;
        var cut = EraserStroke(gesture, diameter);
        var direct = Subtract(ink, cut);
        if (direct is not null) return direct;
        if (depth <= 0) return ink;

        if (gesture.Count > 2)
        {
            int mid = gesture.Count / 2; // the split point belongs to BOTH halves, so C1 u C2 == C
            return SubtractStroke(
                SubtractStroke(ink, gesture.Take(mid + 1).ToList(), diameter, depth - 1),
                gesture.Skip(mid).ToList(), diameter, depth - 1);
        }
        if (gesture.Count < 2 || (gesture[1] - gesture[0]).Length < 1) return ink; // failed leaf
        var m = new Point((gesture[0].X + gesture[1].X) / 2, (gesture[0].Y + gesture[1].Y) / 2);
        return SubtractStroke(
            SubtractStroke(ink, new[] { gesture[0], m }, diameter, depth - 1),
            new[] { m, gesture[1] }, diameter, depth - 1);
    }

    /// <summary>
    /// Survey cullInkSliverPolygons (paperAnnotationGeometry.js:1586-1615). Boolean
    /// subtraction legitimately emits arbitrarily thin crescents that persist as
    /// hairline streaks of ink colour where the user just erased. Drop surviving
    /// components whose area OR mean thickness (2*area/perimeter) is far below what
    /// ink drawn at <paramref name="width"/> could visibly be; holes only have to
    /// clear the numeric floor. A full pen dot (area ~ 0.785*w^2) survives both.
    /// </summary>
    public static Geometry CullSlivers(Geometry geometry, double width)
    {
        if (geometry is null || geometry.IsEmpty()) return Geometry.Empty;
        double w = double.IsFinite(width) && width > 0 ? width : 1;
        double numericAreaFloor = w * w * 1e-12;
        double minArea = Math.Max(numericAreaFloor, Math.Min(0.4 * w, 0.35 * w * w));
        double meanWidthCullFloor = 0.15 * w * 0.94;

        var flat = geometry.GetFlattenedPathGeometry(Tolerance, ToleranceType.Absolute);
        int n = flat.Figures.Count;
        if (n == 0) return Geometry.Empty;

        var area = new double[n];
        var perimeter = new double[n];
        var single = new PathGeometry[n];
        for (int i = 0; i < n; i++)
        {
            (area[i], perimeter[i]) = FigureMetrics(flat.Figures[i]);
            single[i] = new PathGeometry(new[] { flat.Figures[i].Clone() });
        }

        // ponytail: O(n^2) containment to tell outer rings from holes - ink geometry
        // has a handful of figures. Swap for a sweep only if that stops being true.
        var owner = new int[n];
        for (int i = 0; i < n; i++)
        {
            owner[i] = -1;
            var probe = flat.Figures[i].StartPoint;
            for (int j = 0; j < n; j++)
            {
                if (i == j || area[j] <= area[i]) continue;
                if (single[j].FillContains(probe) && (owner[i] < 0 || area[j] < area[owner[i]]))
                    owner[i] = j;
            }
        }

        var keep = new bool[n];
        for (int i = 0; i < n; i++)
        {
            if (owner[i] >= 0)
                continue; // holes are judged below, once their outer ring is known
            keep[i] = area[i] >= minArea
                && perimeter[i] > w * 1e-12
                && (2 * area[i]) / perimeter[i] >= meanWidthCullFloor;
        }
        for (int i = 0; i < n; i++)
        {
            if (owner[i] < 0) continue;
            keep[i] = keep[owner[i]] && area[i] > numericAreaFloor;
        }

        var kept = new PathGeometry { FillRule = flat.FillRule };
        for (int i = 0; i < n; i++)
            if (keep[i]) kept.Figures.Add(flat.Figures[i].Clone());
        return kept.Figures.Count == 0 ? Geometry.Empty : kept;
    }

    /// <summary>
    /// Nothing left to draw. Survey decides this from the surviving polygon set, so
    /// judge the figures - a bounding box is neither an upper nor a lower bound on
    /// the ink that is actually there.
    /// </summary>
    public static bool IsEmpty(Geometry geometry)
    {
        if (geometry is null || geometry.IsEmpty()) return true;
        var flat = geometry.GetFlattenedPathGeometry(Tolerance, ToleranceType.Absolute);
        foreach (var fig in flat.Figures)
        {
            (double a, _) = FigureMetrics(fig);
            if (a > 0) return false;
        }
        return true;
    }

    /// <summary>Absolute area and perimeter of one flattened (polyline) figure.</summary>
    private static (double Area, double Perimeter) FigureMetrics(PathFigure figure)
    {
        var pts = new List<Point> { figure.StartPoint };
        foreach (var seg in figure.Segments)
        {
            switch (seg)
            {
                case LineSegment ls: pts.Add(ls.Point); break;
                case PolyLineSegment pls: pts.AddRange(pls.Points); break;
            }
        }
        if (pts.Count < 3) return (0, 0);
        double area = 0, perim = 0;
        for (int i = 0, prev = pts.Count - 1; i < pts.Count; prev = i, i++)
        {
            area += pts[prev].X * pts[i].Y - pts[i].X * pts[prev].Y;
            perim += (pts[i] - pts[prev]).Length;
        }
        return (Math.Abs(area) / 2, perim);
    }

    private static PathGeometry EllipseAt(Point center, double radius)
    {
        var g = new PathGeometry();
        g.AddGeometry(new EllipseGeometry(center, radius, radius));
        return g;
    }
}
