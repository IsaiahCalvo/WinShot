using SD = System.Drawing;

namespace WinShot.Editor;

internal static class BackgroundFill
{
    private readonly record struct Rgb(double B, double G, double R)
    {
        public static Rgb operator +(Rgb a, Rgb b) => new(a.B + b.B, a.G + b.G, a.R + b.R);
        public static Rgb operator -(Rgb a, Rgb b) => a + b * -1;
        public static Rgb operator *(Rgb a, double factor) => new(a.B * factor, a.G * factor, a.R * factor);
        public double Error(Rgb other) => Math.Abs(B - other.B) + Math.Abs(G - other.G) + Math.Abs(R - other.R);
    }

    private readonly record struct Sample(double X, double Y, Rgb Color);
    private readonly record struct Edge(int Side, int Index, Sample[] Samples);
    private delegate Rgb Model(double x, double y);

    // Read each edge from the same source. The outermost sample at each position
    // scores the models, independently of the nearer samples used to fit them.
    internal static void Fill(byte[] source, int width, int height, SD.Rectangle box,
        IReadOnlyList<SD.Rectangle> masks, byte[] output, SD.Rectangle tile)
    {
        var perimeter = SD.Rectangle.Inflate(box, 3, 3);
        var exclusions = masks.Where(m => m.IntersectsWith(perimeter)).ToArray();
        var edges = new List<Edge>();
        for (int side = 0; side < 4; side++)
        for (int index = -3; index < (side < 2 ? box.Height : box.Width) + 3; index++)
        {
            var samples = new List<Sample>(3);
            for (int distance = 1; distance <= 3; distance++)
            {
                int x = side == 0 ? -distance : side == 1 ? box.Width - 1 + distance : index;
                int y = side == 2 ? -distance : side == 3 ? box.Height - 1 + distance : index;
                int sx = box.X + x, sy = box.Y + y;
                if ((uint)sx >= (uint)width || (uint)sy >= (uint)height || exclusions.Any(m => m.Contains(sx, sy)))
                    continue;
                int offset = (sy * width + sx) * 4;
                samples.Add(new(x, y, new(source[offset], source[offset + 1], source[offset + 2])));
            }
            if (samples.Count > 0) edges.Add(new(side, index, samples.ToArray()));
        }

        var heldOut = edges.Where(e => e.Samples.Length > 1 && OnEdge(e, box.Size))
            .Select(e => e.Samples[^1]).ToArray();
        var models = Fit(edges, box.Size, holdOut: true);
        int best = 0;
        double lowest = double.PositiveInfinity;
        for (int i = 0; i < models.Length && heldOut.Length > 0; i++)
        {
            if (models[i] is not { } model) continue;
            double error = Median(heldOut.Select(p => p.Color.Error(model(p.X, p.Y))));
            if (error + 1e-8 >= lowest) continue;
            lowest = error;
            best = i;
        }
        Model fill = Fit(edges, box.Size, holdOut: false)[best] ?? ((_, _) => default);
        for (int y = 0; y < box.Height; y++)
        for (int x = 0; x < box.Width; x++)
        {
            var color = fill(x, y);
            int at = ((box.Y + y - tile.Y) * tile.Width + box.X + x - tile.X) * 4;
            output[at] = Channel(color.B);
            output[at + 1] = Channel(color.G);
            output[at + 2] = Channel(color.R);
            output[at + 3] = 255;
        }
    }

    private static byte Channel(double value) => (byte)Math.Clamp(Math.Floor(value + 0.50000001), 0, 255);

    private static double Median(IEnumerable<double> numbers)
    {
        var values = numbers.ToArray();
        if (values.Length == 0) return 0;
        Array.Sort(values);
        return (values[(values.Length - 1) / 2] + values[values.Length / 2]) * .5;
    }

    private static Rgb MedianColor(IEnumerable<Rgb> colors) =>
        new(Median(colors.Select(p => p.B)), Median(colors.Select(p => p.G)), Median(colors.Select(p => p.R)));

    private static bool OnEdge(Edge edge, SD.Size size) =>
        edge.Index >= 0 && edge.Index < (edge.Side < 2 ? size.Height : size.Width);

    private static Model?[] Fit(List<Edge> edges, SD.Size size, bool holdOut)
    {
        var samples = new List<Sample>(edges.Count);
        var profiles = new Rgb?[4][];
        // Extend profiles across the corners so a held-out sample outside the box
        // is scored against its actual row or column, even at a stripe boundary.
        for (int i = 0; i < 4; i++) profiles[i] = new Rgb?[(i < 2 ? size.Height : size.Width) + 6];
        foreach (var edge in edges)
        {
            var values = edge.Samples.AsSpan(0, Math.Max(1, edge.Samples.Length - (holdOut ? 1 : 0))).ToArray();
            var color = MedianColor(values.Select(p => p.Color));
            if (OnEdge(edge, size))
                samples.Add(new(Median(values.Select(p => p.X)), Median(values.Select(p => p.Y)), color));
            profiles[edge.Side][edge.Index + 3] = color;
        }
        var uniform = MedianColor(samples.Select(p => p.Color));
        var left = Complete(profiles[0]);
        var right = Complete(profiles[1]);
        var top = Complete(profiles[2]);
        var bottom = Complete(profiles[3]);
        return [(_, _) => uniform, Plane(samples),
            left is null || right is null ? null : (x, y) => Blend(left[At(y, size.Height)], right[At(y, size.Height)], (x + 1) / (size.Width + 1)),
            top is null || bottom is null ? null : (x, y) => Blend(top[At(x, size.Width)], bottom[At(x, size.Width)], (y + 1) / (size.Height + 1))];
    }

    private static int At(double position, int length) => Math.Clamp((int)position + 3, 0, length + 5);
    private static Rgb Blend(Rgb a, Rgb b, double fraction) => a + (b - a) * Math.Clamp(fraction, 0, 1);

    private static Rgb[]? Complete(Rgb?[] profile)
    {
        int first = Array.FindIndex(profile, color => color.HasValue);
        if (first < 0) return null;
        var values = new Rgb[profile.Length];
        Array.Fill(values, profile[first]!.Value, 0, first + 1);
        int previous = first;
        for (int next = first + 1; next < profile.Length; next++)
        {
            if (profile[next] is not { } color) continue;
            for (int i = previous + 1; i <= next; i++)
                values[i] = Blend(values[previous], color, (i - previous) / (double)(next - previous));
            previous = next;
        }
        Array.Fill(values, values[previous], previous + 1, values.Length - previous - 1);
        return values;
    }

    private static Model? Plane(List<Sample> samples)
    {
        if (samples.Count < 3) return null;
        double centerX = samples.Average(p => p.X), centerY = samples.Average(p => p.Y);
        double xx = 0, yy = 0, xy = 0;
        Rgb sum = default, xc = default, yc = default;
        foreach (var p in samples)
        {
            double x = p.X - centerX, y = p.Y - centerY;
            xx += x * x;
            yy += y * y;
            xy += x * y;
            sum += p.Color;
            xc += p.Color * x;
            yc += p.Color * y;
        }
        double determinant = xx * yy - xy * xy;
        if (determinant <= 1e-8) return null;
        var a = (xc * yy - yc * xy) * (1 / determinant);
        var b = (yc * xx - xc * xy) * (1 / determinant);
        var mean = sum * (1d / samples.Count);
        return (x, y) => mean + a * (x - centerX) + b * (y - centerY);
    }
}
