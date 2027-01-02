using System.Drawing.Drawing2D;
using System.IO;
using SD = System.Drawing;

namespace WinShot.Core;

internal static class CaptureIcons
{
    private static readonly Dictionary<string, SD.Point[][]> Paths = Load();

    private static Dictionary<string, SD.Point[][]> Load()
    {
        using var input = new StreamReader(typeof(CaptureIcons).Assembly.GetManifestResourceStream("CaptureIcons")!);
        var paths = new Dictionary<string, SD.Point[][]>();
        while (input.ReadLine() is string line)
        {
            if (!line.StartsWith("CAPTURE_ICON(", StringComparison.Ordinal)) continue;
            var strokes = line.Split('"')[1].Split('M', StringSplitOptions.RemoveEmptyEntries);
            paths.Add(line[13..line.IndexOf(',')], strokes.Select(stroke =>
                stroke.Split(' ', StringSplitOptions.RemoveEmptyEntries).Select(int.Parse)
                    .Chunk(2).Select(pair => new SD.Point(pair[0], pair[1])).ToArray()).ToArray());
        }
        return paths;
    }

    internal static System.Windows.Media.Geometry Geometry(string key)
    {
        var geometry = new System.Windows.Media.StreamGeometry();
        using (var context = geometry.Open())
        {
            foreach (var stroke in Paths[key])
            {
                context.BeginFigure(new System.Windows.Point(stroke[0].X, stroke[0].Y), false, false);
                foreach (var point in stroke.Skip(1))
                    context.LineTo(new System.Windows.Point(point.X, point.Y), true, false);
            }
        }
        geometry.Freeze();
        return geometry;
    }

    internal static void Draw(SD.Graphics g, string key, SD.Rectangle rect, SD.Color ink)
    {
        var saved = g.Save();
        try
        {
            float size = Math.Min(rect.Width, rect.Height);
            g.TranslateTransform(rect.X + (rect.Width - size) / 2, rect.Y + (rect.Height - size) / 2);
            g.ScaleTransform(size / 24, size / 24);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            using var pen = new SD.Pen(ink, 1.9f) { StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round };
            foreach (var stroke in Paths[key]) g.DrawLines(pen, stroke);
        }
        finally { g.Restore(saved); }
    }
}
