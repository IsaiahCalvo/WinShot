using System.Windows;
using System.Windows.Media;

namespace WinShot.Editor;

internal readonly record struct PolylineControls(double OutX, double OutY, double InX, double InY)
{
    internal static PolylineControls FromPoints(Point from, Point control1, Point control2, Point to)
        => new(control1.X - from.X, control1.Y - from.Y, control2.X - to.X, control2.Y - to.Y);

    internal bool IsFinite => double.IsFinite(OutX) && double.IsFinite(OutY)
        && double.IsFinite(InX) && double.IsFinite(InY);
}

internal static class PolylineSpline
{
    internal const int StepsPerSpan = 48;

    internal static IReadOnlyList<Point> Sample(IReadOnlyList<Point> corners, PolylineControls[]? controls = null)
    {
        if (corners.Count < 2)
            return corners;

        var points = new List<Point>((corners.Count - 1) * StepsPerSpan + 1);
        for (int i = 0; i < corners.Count - 1; i++)
        {
            var span = SpanAt(corners, i, controls);
            points.Add(span.Start);
            for (int k = 1; k < StepsPerSpan; k++)
                points.Add(span.At((double)k / StepsPerSpan));
        }
        points.Add(corners[^1]);
        return points;
    }

    internal static Point PointAt(IReadOnlyList<Point> corners, int side, double fraction, PolylineControls[]? controls = null)
        => SpanAt(corners, side, controls).At(fraction);

    internal static PathFigure Figure(IReadOnlyList<Point> corners, PolylineControls[]? controls)
    {
        var figure = new PathFigure { StartPoint = corners[0], IsFilled = false };
        for (int i = 0; i < corners.Count - 1; i++)
        {
            var span = SpanAt(corners, i, controls);
            figure.Segments.Add(new BezierSegment(span.Control1, span.Control2, span.End, true));
        }
        return figure;
    }

    internal static PolylineControls[] Split(IReadOnlyList<Point> points, PolylineControls[]? controls, int side, double fraction, out Point corner)
    {
        var result = new PolylineControls[points.Count];
        for (int i = 0; i < points.Count - 1; i++)
        {
            if (i == side) continue;
            var span = SpanAt(points, i, controls);
            result[i > side ? i + 1 : i] = span.Controls;
        }
        var split = SpanAt(points, side, controls);
        Point Mix(Point a, Point b) => a + (b - a) * fraction;
        Point a = Mix(split.Start, split.Control1), b = Mix(split.Control1, split.Control2), c = Mix(split.Control2, split.End);
        Point ac = Mix(a, b), bc = Mix(b, c);
        corner = Mix(ac, bc);
        result[side] = PolylineControls.FromPoints(split.Start, a, ac, corner);
        result[side + 1] = PolylineControls.FromPoints(corner, bc, c, split.End);
        return result;
    }

    internal static PolylineControls[]? WithoutCorner(PolylineControls[]? controls, int count, int corner)
    {
        if (controls is null || controls.Length != count - 1) return null;
        if (corner == 0) return controls[1..];
        if (corner == count - 1) return controls[..^1];
        var merged = new PolylineControls(controls[corner - 1].OutX, controls[corner - 1].OutY,
            controls[corner].InX, controls[corner].InY);
        return [.. controls[..(corner - 1)], merged, .. controls[(corner + 1)..]];
    }

    private readonly record struct Span(Point Start, Point Control1, Point Control2, Point End)
    {
        internal PolylineControls Controls => PolylineControls.FromPoints(Start, Control1, Control2, End);
        internal Point At(double t)
        {
            double other = 1 - t;
            return Start + (Control1 - Start) * (3 * other * other * t)
                + (Control2 - Start) * (3 * other * t * t) + (End - Start) * (t * t * t);
        }
    }

    private static Span SpanAt(IReadOnlyList<Point> corners, int side, PolylineControls[]? controls)
    {
        Point start = corners[side], end = corners[side + 1];
        if (controls is not null && controls.Length == corners.Count - 1 && controls[side] is { IsFinite: true } custom)
            return new Span(start, start + new Vector(custom.OutX, custom.OutY), end + new Vector(custom.InX, custom.InY), end);
        Vector delta = end - start;
        if (corners.Count == 2 || start == end) return new Span(start, start + delta / 3, end - delta / 3, end);
        Vector a = ((CatmullPointAt(corners, side, 1.0 / 3) - start) * 27 - delta) / 6;
        Vector b = ((CatmullPointAt(corners, side, 2.0 / 3) - start) * 27 - delta * 8) / 6;
        return new Span(start, start + (2 * a - b) / 3, start + (2 * b - a) / 3, end);
    }

    private static Point CatmullPointAt(IReadOnlyList<Point> corners, int side, double fraction)
    {
        Point a = corners[side], b = corners[side + 1];
        Point left = side > 0 ? corners[side - 1] : a + (a - b);
        Point right = side + 2 < corners.Count ? corners[side + 2] : b + (b - a);
        return Interpolate(left, a, b, right, fraction);
    }

    internal static (int Side, double Fraction)? NearestEdge(
        IReadOnlyList<Point> points, Point target, double tolerance, bool closed)
    {
        int sides = closed ? points.Count : points.Count - 1;
        double best = tolerance * tolerance;
        (int, double)? hit = null;
        for (int i = 0; i < sides; i++)
        {
            Point a = points[i];
            Vector direction = points[(i + 1) % points.Count] - a;
            double lengthSquared = direction.LengthSquared;
            if (lengthSquared == 0) continue;
            double fraction = Math.Clamp(Vector.Multiply(target - a, direction) / lengthSquared, 0, 1);
            double distance = (target - (a + fraction * direction)).LengthSquared;
            if (distance > best || (hit is not null && distance == best)) continue;
            hit = (i, fraction);
            best = distance;
        }
        return hit;
    }

    private static Point Interpolate(Point p0, Point p1, Point p2, Point p3, double fraction)
    {
        static double Interval(Point a, Point b) => Math.Max(Math.Sqrt((b - a).Length), 1e-6);
        double t1 = Interval(p0, p1), t2 = t1 + Interval(p1, p2), t3 = t2 + Interval(p2, p3);
        double t = t1 + (t2 - t1) * fraction;
        Point Mix(Point a, Point b, double start, double end) => a + (b - a) * ((t - start) / (end - start));
        Point a1 = Mix(p0, p1, 0, t1), a2 = Mix(p1, p2, t1, t2), a3 = Mix(p2, p3, t2, t3);
        return Mix(Mix(a1, a2, 0, t2), Mix(a2, a3, t1, t3), t1, t2);
    }
}
