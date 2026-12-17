using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.Drawing.Drawing2D;
using SD = System.Drawing;
using W = System.Windows;
using Point = System.Drawing.PointF;

namespace WinShot.Core;

/// <summary>Borrowed bitmaps. Callers must not dispose them. All access to the
/// shared GDI+ paths is serialized, including the initial bounds calculation.</summary>
public static class SvgIcons
{
    private const int MaxIcons = 256;
    private const int MaxPixels = 1024 * 1024;
    private static readonly Dictionary<(string, int, int), SD.Bitmap> Icons = new();
    private static readonly Queue<(string, int, int)> Order = new();
    private static readonly Dictionary<string, Asset> Assets = new(StringComparer.Ordinal);
    private static int _pixels;

    public static SD.Bitmap? Get(string assetName, int pixelSize, SD.Color color)
    {
        var key = (assetName, pixelSize, color.ToArgb());
        lock (Icons)
        {
            if (Icons.TryGetValue(key, out var hit)) return hit;
            if (pixelSize <= 0 || (long)pixelSize * pixelSize > MaxPixels) return null;
            var icon = RenderSvgIcon(assetName, pixelSize, color);
            if (icon is null) return null;
            int pixels = pixelSize * pixelSize;
            while (Icons.Count >= MaxIcons || _pixels + pixels > MaxPixels)
            {
                var oldest = Order.Dequeue();
                // Existing callers borrow the actual bitmap and can still be painting
                // it. Drop our reference; disposal during eviction would race them.
                Icons.Remove(oldest);
                _pixels -= oldest.Item2 * oldest.Item2;
            }
            Order.Enqueue(key);
            Icons.Add(key, icon);
            _pixels += pixels;
            return icon;
        }
    }

    public static W.Size? OpticalExtent(string assetName, int pixelSize)
    {
        lock (Icons)
        {
            if (Load(assetName) is not { } asset) return null;
            double scale = asset.Fit(pixelSize);
            return new W.Size(asset.Ink.Width * scale, asset.Ink.Height * scale);
        }
    }

    public static W.Rect? ContentExtent(string assetName)
    {
        lock (Icons) return Load(assetName)?.Ink;
    }

    private sealed record Shape(GraphicsPath Path, bool Fill, float Width, LineCap Cap, LineJoin Join)
    {
        public SD.Pen? Pen(SD.Color color) => Width <= 0 ? null : new SD.Pen(color, Width)
        {
            StartCap = Cap, EndCap = Cap, LineJoin = Join
        };
    }

    private sealed record Asset(W.Rect Grid, W.Rect Ink, List<Shape> Shapes)
    {
        // Fit the original viewBox, not the ink. The close X is deliberately smaller than the pin.
        public double Fit(int size) => Math.Max(0, size - 2 * Math.Max(1, size * .06)) / Math.Max(Grid.Width, Grid.Height);
    }

    private static Asset? Load(string name)
    {
        if (Assets.TryGetValue(name, out var cached)) return cached;
        if (!name.StartsWith("quick-access-", StringComparison.Ordinal) || !name.EndsWith(".svg", StringComparison.Ordinal))
            return null;
        using var stream = typeof(SvgIcons).Assembly.GetManifestResourceStream($"WinShot.Assets.{name}");
        if (stream is null) return null;
        using var reader = new StreamReader(stream);
        var asset = Parse(reader.ReadToEnd());
        Assets.Add(name, asset);
        return asset;
    }

    private static SD.Bitmap? RenderSvgIcon(string assetName, int pixelSize, SD.Color color)
    {
        SD.Bitmap? bitmap = null;
        try
        {
            if (Load(assetName) is not { } asset) return null;
            bitmap = new SD.Bitmap(pixelSize, pixelSize, PixelFormat.Format32bppPArgb);
            using var graphics = SD.Graphics.FromImage(bitmap);
            graphics.SmoothingMode = SmoothingMode.AntiAlias;
            graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
            var box = asset.Grid;
            double scale = asset.Fit(pixelSize);
            if (scale == 0) return bitmap;
            graphics.TranslateTransform((float)(pixelSize * .5 - (box.X + box.Width * .5) * scale),
                (float)(pixelSize * .5 - (box.Y + box.Height * .5) * scale));
            graphics.ScaleTransform((float)scale, (float)scale);
            using var brush = new SD.SolidBrush(color);
            foreach (var shape in asset.Shapes)
            {
                if (shape.Fill) graphics.FillPath(brush, shape.Path);
                using var pen = shape.Pen(color);
                if (pen != null) graphics.DrawPath(pen, shape.Path);
            }
            return bitmap;
        }
        catch (Exception ex)
        {
            bitmap?.Dispose();
            Log.Error($"SVG icon '{assetName}' could not be rendered", ex);
            return null;
        }
    }

    // Only flat, monochrome embedded assets are accepted. Paint values select whether
    // to use the caller's tint. Unspecified caps and joins retain the shipped round style.
    private static Asset Parse(ReadOnlySpan<char> svg)
    {
        List<Shape> shapes = [];
        var box = new W.Rect(0, 0, 24, 24);
        var ink = W.Rect.Empty;
        ReadOnlySpan<char> root = default;
        while (svg.IndexOf('<') is int start && start >= 0)
        {
            svg = svg[(start + 1)..];
            int end = svg.IndexOf('>');
            var tag = svg[..end].Trim();
            svg = svg[(end + 1)..];
            int split = tag.IndexOfAny(" \r\n\t");
            if (split < 0) continue;
            var kind = tag[..split];
            var attrs = new Attributes(tag[split..], root);
            if (kind is "svg")
            {
                root = tag[split..];
                var grid = new Numbers(attrs.Get("viewBox"));
                if (grid.More) box = new W.Rect(grid.Read(), grid.Read(), grid.Read(), grid.Read());
                continue;
            }
            if (kind is not ("path" or "rect" or "line" or "circle" or "ellipse" or "polyline" or "polygon")) continue;
            bool fill = !attrs.Get("fill").Equals("none", StringComparison.OrdinalIgnoreCase);
            var stroke = attrs.Get("stroke");
            float width = stroke.IsEmpty || stroke.Equals("none", StringComparison.OrdinalIgnoreCase)
                ? 0 : attrs.Number("stroke-width", 1);
            if (!fill && width <= 0) continue;
            var path = new GraphicsPath(attrs.Get("fill-rule") is "evenodd" ? FillMode.Alternate : FillMode.Winding);
            AddShape(path, kind, attrs);
            var shape = new Shape(path, fill, width,
                attrs.Get("stroke-linecap") switch { "butt" => LineCap.Flat, "square" => LineCap.Square, _ => LineCap.Round },
                attrs.Get("stroke-linejoin") switch { "miter" => LineJoin.Miter, "bevel" => LineJoin.Bevel, _ => LineJoin.Round });
            shapes.Add(shape);
            using var pen = shape.Pen(SD.Color.White);
            var bounds = Bounds(path, pen);
            ink.Union(new W.Rect(bounds.X, bounds.Y, bounds.Width, bounds.Height));
        }
        return new Asset(box, ink.IsEmpty ? box : ink, shapes);
    }

    private readonly ref struct Attributes(ReadOnlySpan<char> local, ReadOnlySpan<char> root)
    {
        private readonly ReadOnlySpan<char> _local = local;
        private readonly ReadOnlySpan<char> _root = root;

        public float Number(string name, float fallback = 0) =>
            float.TryParse(Get(name), NumberStyles.Float, CultureInfo.InvariantCulture, out float n) ? n : fallback;

        public ReadOnlySpan<char> Get(string name)
        {
            var value = Find(_local, name);
            return value.IsEmpty ? Find(_root, name) : value;
        }

        private static ReadOnlySpan<char> Find(ReadOnlySpan<char> tag, string name)
        {
            while (tag.IndexOf('=') is int eq && eq >= 0)
            {
                var key = tag[..eq].Trim();
                tag = tag[(eq + 1)..].TrimStart();
                int end = tag[1..].IndexOf(tag[0]) + 1;
                if (end == 0) throw new FormatException("Unclosed SVG attribute");
                if (key.SequenceEqual(name)) return tag[1..end];
                tag = tag[(end + 1)..];
            }
            return default;
        }
    }

    private static void AddShape(GraphicsPath path, ReadOnlySpan<char> kind, Attributes a)
    {
        switch (kind)
        {
            case "path":
                AddPath(path, a.Get("d"));
                break;
            case "line":
                path.AddLine(a.Number("x1"), a.Number("y1"), a.Number("x2"), a.Number("y2"));
                break;
            case "circle":
            case "ellipse":
                float rx = a.Number("rx", a.Number("r")), ry = a.Number("ry", a.Number("r"));
                path.AddEllipse(a.Number("cx") - rx, a.Number("cy") - ry, rx * 2, ry * 2);
                break;
            case "rect":
                float x = a.Number("x"), y = a.Number("y"), w = a.Number("width"), h = a.Number("height");
                float dx = Math.Min(w, 2 * a.Number("rx", a.Number("ry")));
                float dy = Math.Min(h, 2 * a.Number("ry", a.Number("rx")));
                if (dx <= 0 || dy <= 0) path.AddRectangle(new SD.RectangleF(x, y, w, h));
                else
                {
                    path.AddArc(x, y, dx, dy, 180, 90);
                    path.AddArc(x + w - dx, y, dx, dy, 270, 90);
                    path.AddArc(x + w - dx, y + h - dy, dx, dy, 0, 90);
                    path.AddArc(x, y + h - dy, dx, dy, 90, 90);
                    path.CloseFigure();
                }
                break;
            default:
                var points = new Numbers(a.Get("points"));
                var previous = points.Pair(default);
                while (points.More)
                {
                    var next = points.Pair(default);
                    path.AddLine(previous, next);
                    previous = next;
                }
                if (kind is "polygon") path.CloseFigure();
                break;
        }
    }

    private ref struct Numbers(ReadOnlySpan<char> data)
    {
        private ReadOnlySpan<char> _rest = data;

        public bool More
        {
            get
            {
                while (!_rest.IsEmpty && (_rest[0] == ',' || char.IsWhiteSpace(_rest[0]))) _rest = _rest[1..];
                return !_rest.IsEmpty;
            }
        }

        public char Command(char previous)
        {
            if (!char.IsAsciiLetter(_rest[0])) return previous;
            char c = _rest[0];
            _rest = _rest[1..];
            return c;
        }

        public bool Flag()
        {
            if (!More || _rest[0] is not ('0' or '1')) throw new FormatException("Expected arc flag");
            bool value = _rest[0] == '1';
            _rest = _rest[1..];
            return value;
        }

        public Point Pair(Point origin) => new(origin.X + Read(), origin.Y + Read());

        public float Read()
        {
            if (!More) throw new FormatException("Missing coordinate");
            int i = _rest[0] is '+' or '-' ? 1 : 0;
            while (i < _rest.Length && char.IsAsciiDigit(_rest[i])) i++;
            if (i < _rest.Length && _rest[i] == '.')
            {
                i++;
                while (i < _rest.Length && char.IsAsciiDigit(_rest[i])) i++;
            }
            if (i < _rest.Length && _rest[i] is 'e' or 'E')
            {
                i++;
                if (i < _rest.Length && _rest[i] is '+' or '-') i++;
                while (i < _rest.Length && char.IsAsciiDigit(_rest[i])) i++;
            }
            float n = float.Parse(_rest[..i], NumberStyles.Float, CultureInfo.InvariantCulture);
            _rest = _rest[i..];
            return n;
        }
    }

    private static Point Reflect(Point p, Point handle) => new(2 * p.X - handle.X, 2 * p.Y - handle.Y);
    private static Point Third(Point p, Point q) => new((p.X + 2 * q.X) / 3, (p.Y + 2 * q.Y) / 3);

    internal static void AddPath(GraphicsPath path, ReadOnlySpan<char> data)
    {
        var numbers = new Numbers(data);
        Point p = default, start = default, handle = default;
        char cmd = default, previous = default;
        while (numbers.More)
        {
            cmd = numbers.Command(cmd);
            var origin = char.IsAsciiLetterLower(cmd) ? p : default;
            char op = char.ToUpperInvariant(cmd);
            Point next;
            switch (op)
            {
                case 'M':
                    path.StartFigure();
                    next = start = numbers.Pair(origin);
                    cmd = cmd == 'm' ? 'l' : 'L';
                    break;
                case 'H':
                case 'V':
                case 'L':
                    next = op switch
                    {
                        'H' => new Point(origin.X + numbers.Read(), p.Y),
                        'V' => new Point(p.X, origin.Y + numbers.Read()),
                        _ => numbers.Pair(origin)
                    };
                    path.AddLine(p, next);
                    break;
                case 'C':
                case 'S':
                    var first = op == 'C' ? numbers.Pair(origin) :
                        previous is 'C' or 'S' ? Reflect(p, handle) : p;
                    handle = numbers.Pair(origin);
                    next = numbers.Pair(origin);
                    path.AddBezier(p, first, handle, next);
                    break;
                case 'Q':
                case 'T':
                    handle = op == 'Q' ? numbers.Pair(origin) :
                        previous is 'Q' or 'T' ? Reflect(p, handle) : p;
                    next = numbers.Pair(origin);
                    path.AddBezier(p, Third(p, handle), Third(next, handle), next);
                    break;
                case 'A':
                    float rx = numbers.Read(), ry = numbers.Read(), angle = numbers.Read();
                    bool large = numbers.Flag(), sweep = numbers.Flag();
                    next = numbers.Pair(origin);
                    Arc(path, p, next, Math.Abs(rx), Math.Abs(ry), angle, large, sweep);
                    break;
                case 'Z':
                    path.CloseFigure();
                    next = start;
                    cmd = default;
                    break;
                default:
                    throw new FormatException($"Invalid SVG path command '{cmd}'");
            }
            previous = op;
            p = next;
        }
    }

    // SVG endpoint-to-center conversion in unit-circle coordinates. Map each cubic's
    // tangent handles back through the ellipse's rotation and independent radii.
    private static void Arc(GraphicsPath path, Point from, Point to, double rx, double ry,
        double angle, bool large, bool sweep)
    {
        if (from == to) return;
        if (rx == 0 || ry == 0)
        {
            path.AddLine(from, to);
            return;
        }
        var (sin, cos) = Math.SinCos(angle * Math.PI / 180);
        double dx = (from.X - to.X) / 2d, dy = (from.Y - to.Y) / 2d;
        double x = (cos * dx + sin * dy) / rx, y = (cos * dy - sin * dx) / ry;
        double d = x * x + y * y;
        if (d > 1)
        {
            double factor = Math.Sqrt(d);
            rx *= factor;
            ry *= factor;
            x /= factor;
            y /= factor;
            d = 1;
        }
        double offset = (large == sweep ? -1 : 1) * Math.Sqrt((1 - d) / d);
        double cx = y * offset, cy = -x * offset;
        double a = Math.Atan2(y - cy, x - cx);
        double delta = Math.Atan2(-y - cy, -x - cx) - a;
        if (sweep && delta < 0) delta += Math.Tau;
        if (!sweep && delta > 0) delta -= Math.Tau;
        int count = Math.Clamp((int)Math.Floor(Math.Abs(delta) / (Math.PI / 2)) + 1, 1, 4);
        double step = delta / count;
        double tangent = 4d / 3 * Math.Tan(step / 4);
        Point Map(double t, double h)
        {
            var (s, c) = Math.SinCos(t);
            double u = (cx + c - h * s) * rx, v = (cy + s + h * c) * ry;
            return new Point((float)((from.X + to.X) / 2d + cos * u - sin * v),
                (float)((from.Y + to.Y) / 2d + sin * u + cos * v));
        }
        var p = from;
        for (int i = 0; i < count; i++)
        {
            var q = i == count - 1 ? to : Map(a + step, 0);
            path.AddBezier(p, Map(a, tangent), Map(a + step, -tangent), q);
            p = q;
            a += step;
        }
    }

    private static SD.RectangleF Bounds(GraphicsPath path, SD.Pen? pen)
    {
        if (pen is null)
        {
            // GetBounds includes off-curve control points. Flatten a copy only for measurement.
            using var outline = (GraphicsPath)path.Clone();
            outline.Flatten(null, .001f);
            return outline.GetBounds();
        }
        if (pen.StartCap != LineCap.Round || pen.LineJoin != LineJoin.Round)
            return path.GetBounds(null, pen);
        var types = path.PathTypes;
        if (!types.Any(t => (t & 7) == (int)PathPointType.Bezier))
        {
            // GDI+ pads by a full pen width for round caps. The actual radius is half.
            var bounds = path.GetBounds();
            bounds.Inflate(pen.Width / 2, pen.Width / 2);
            return bounds;
        }

        // Match the shipped optical measurements: sample cubic strokes at quarter
        // intervals along the normal, including round caps at the subpath ends.
        // The rasterizer always uses the original, unsampled path.
        var points = path.PathPoints;
        using var edges = new GraphicsPath();
        float r = pen.Width / 2;
        for (int i = 0; i < points.Length; i++)
        {
            if ((types[i] & 7) != (int)PathPointType.Bezier)
            {
                edges.AddEllipse(points[i].X - r, points[i].Y - r, 2 * r, 2 * r);
                continue;
            }
            Point a = points[i - 1], b = points[i], c = points[i + 1], d = points[i + 2];
            for (float t = 0; t <= 1; t += .25f)
            {
                float u = 1 - t;
                float x = u * u * u * a.X + 3 * u * t * (u * b.X + t * c.X) + t * t * t * d.X;
                float y = u * u * u * a.Y + 3 * u * t * (u * b.Y + t * c.Y) + t * t * t * d.Y;
                float dx = u * u * (b.X - a.X) + 2 * u * t * (c.X - b.X) + t * t * (d.X - c.X);
                float dy = u * u * (b.Y - a.Y) + 2 * u * t * (c.Y - b.Y) + t * t * (d.Y - c.Y);
                float length = MathF.Sqrt(dx * dx + dy * dy);
                if (length == 0) continue;
                float nx = -dy * r / length, ny = dx * r / length;
                edges.AddLine(x - nx, y - ny, x + nx, y + ny);
            }
            i += 2;
            if (i == points.Length - 1 || (types[i + 1] & 7) == 0)
                edges.AddEllipse(d.X - r, d.Y - r, 2 * r, 2 * r);
        }
        return edges.GetBounds();
    }
}
