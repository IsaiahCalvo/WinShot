using System.Windows;
using System.Windows.Media;

namespace WinShot.Editor;

/// <summary>Builds Survey's nonzero-winding fill from the same crowns as the stroke.</summary>
internal static class CloudFill
{
    internal static void Write(StreamGeometryContext context, CloudShape shape, IReadOnlyList<CloudRun> runs)
    {
        if (!shape.Closed)
            return;

        var crowns = new List<List<Cubic>>();
        foreach (var run in runs)
        {
            List<Cubic>? crown = null;
            Point start = default;
            foreach (var command in run.Commands)
            {
                if (command.Verb == 'M')
                {
                    start = command.P1;
                    crown = null;
                }
                else
                {
                    if (crown is null)
                    {
                        crown = [];
                        crowns.Add(crown);
                    }
                    crown.Add(new(start, command.P1, command.P2, command.P3));
                    start = command.P3;
                }
            }
        }
        if (crowns.Count == 0)
            return;

        var contour = new List<Cubic>();
        double tolerance = Math.Max(1e-3, 0.01 * shape.Size);
        for (int i = 0; i < crowns.Count; i++)
        {
            var crown = crowns[i];
            var next = crowns[(i + 1) % crowns.Count][0].Start;
            var (index, time, distanceSquared) = ClosestPoint(crown, next);
            if (distanceSquared > tolerance * tolerance)
            {
                contour.AddRange(crown);
                continue;
            }
            if (index == 0 && time < 1e-6)
                continue;
            for (int j = 0; j < index; j++)
                contour.Add(crown[j]);
            contour.Add(crown[index].Prefix(time));
        }
        if (contour.Count == 0)
            return;

        bool reverse = Area(contour) < 0;
        WriteChain(context, contour);
        foreach (var run in runs)
        foreach (var lobe in run.Lobes)
        {
            if (lobe.Controls.Length < 6)
                continue;
            var p = lobe.Controls;
            Cubic[] piece = [new(lobe.Start, p[0], p[1], p[2]), new(p[2], p[3], p[4], p[5])];
            double area = Area(piece);
            if (Math.Abs(area) >= 0.25)
                WriteChain(context, area < 0 == reverse ? piece : [piece[1].Reverse(), piece[0].Reverse()]);
        }
        if (shape.Kind == CloudKind.Ellipse || shape.Points.Length < 3)
            return;

        var points = shape.Points;
        double signedArea = 0;
        for (int i = 0; i < points.Length; i++)
            signedArea += Cross(points[i], points[(i + 1) % points.Length]);
        int direction = signedArea < 0 == reverse ? 1 : -1;
        int first = direction > 0 ? 0 : points.Length - 1;
        context.BeginFigure(points[first], isFilled: true, isClosed: false);
        for (int i = 1; i < points.Length; i++)
            context.LineTo(points[first + i * direction], isStroked: false, isSmoothJoin: false);
    }

    private static void WriteChain(StreamGeometryContext context, IReadOnlyList<Cubic> chain)
    {
        var cursor = chain[0].Start;
        context.BeginFigure(cursor, isFilled: true, isClosed: false);
        foreach (var cubic in chain)
        {
            if (Math.Abs(cursor.X - cubic.Start.X) >= 1e-7 || Math.Abs(cursor.Y - cubic.Start.Y) >= 1e-7)
                context.LineTo(cubic.Start, isStroked: false, isSmoothJoin: false);
            context.BezierTo(cubic.Control1, cubic.Control2, cubic.End, isStroked: false, isSmoothJoin: false);
            cursor = cubic.End;
        }
    }

    private static (int Index, double Time, double DistanceSquared) ClosestPoint(List<Cubic> chain, Point target)
    {
        int index = 0;
        double time = 0, best = double.PositiveInfinity;
        for (int i = 0; i < chain.Count; i++)
        for (int step = 0; step <= 24; step++)
        {
            double t = step / 24.0;
            double distance = (chain[i].At(t) - target).LengthSquared;
            if (distance < best)
                (index, time, best) = (i, t, distance);
        }
        double low = Math.Max(0, time - 1.0 / 24), high = Math.Min(1, time + 1.0 / 24);
        var cubic = chain[index];
        for (int i = 0; i < 40; i++)
        {
            double left = low + (high - low) / 3, right = high - (high - low) / 3;
            if ((cubic.At(left) - target).LengthSquared < (cubic.At(right) - target).LengthSquared)
                high = right;
            else
                low = left;
        }
        time = (low + high) / 2;
        return (index, time, (cubic.At(time) - target).LengthSquared);
    }

    private static double Area(IReadOnlyList<Cubic> chain)
    {
        var first = chain[0].Start;
        var cursor = first;
        double area = 0;
        foreach (var cubic in chain)
        {
            area += Cross(cursor, cubic.Start);
            cursor = cubic.Start;
            for (int i = 1; i <= 4; i++)
            {
                var next = cubic.At(i / 4.0);
                area += Cross(cursor, next);
                cursor = next;
            }
        }
        return (area + Cross(cursor, first)) / 2;
    }

    private static double Cross(Point a, Point b) => a.X * b.Y - b.X * a.Y;
    private static Point Mix(Point a, Point b, double t) => a + (b - a) * t;

    private readonly record struct Cubic(Point Start, Point Control1, Point Control2, Point End)
    {
        public Cubic Prefix(double t)
        {
            var a = Mix(Start, Control1, t);
            var b = Mix(Control1, Control2, t);
            var c = Mix(Control2, End, t);
            var d = Mix(a, b, t);
            var e = Mix(b, c, t);
            return new(Start, a, d, Mix(d, e, t));
        }

        public Point At(double t)
        {
            double u = 1 - t;
            return new(u * u * u * Start.X + 3 * u * u * t * Control1.X + 3 * u * t * t * Control2.X + t * t * t * End.X,
                u * u * u * Start.Y + 3 * u * u * t * Control1.Y + 3 * u * t * t * Control2.Y + t * t * t * End.Y);
        }

        public Cubic Reverse() => new(End, Control2, Control1, Start);
    }
}
