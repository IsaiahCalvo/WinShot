using System.IO;
using System.IO.Compression;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Core;
using SD = System.Drawing;
using Shapes = System.Windows.Shapes;

namespace WinShot.Editor;

/// <summary>
/// Serializable description of a single annotation (project schema v1). An instance
/// is attached to each committed canvas element's <c>Tag</c> so "Save project" can
/// round-trip data that is not recoverable from the WPF visual alone (arrow endpoints,
/// step numbers, text styles, …). All geometry is in content pixels (1 DIP = 1 source
/// pixel); <see cref="Tx"/>/<see cref="Ty"/> carry the accumulated translate offset
/// from moves and crop shifts and are refreshed from the element at save time, as is
/// <see cref="Z"/> (the canvas child index).
/// </summary>
internal sealed class AnnotationData
{
    public const string TypeArrow = "arrow";
    public const string TypeCurvedArrow = "curvedArrow";
    public const string TypeLine = "line";
    public const string TypeRectangle = "rectangle";
    public const string TypeEllipse = "ellipse";
    /// <summary>
    /// A click-to-place closed run of vertices. <see cref="Points"/> is the ring in absolute
    /// content coordinates, exactly like an arrow's endpoints — a polygon is a many-sided
    /// rectangle, so it takes the shape controls (fill, border style, cloud) a rectangle does.
    /// Survey emits this type lowercase and so does the app's PDF importer, so drawn and
    /// imported polygons are one code path (annotationCreationCommit.js:223-227).
    /// </summary>
    public const string TypePolygon = "polygon";

    /// <summary>
    /// The same run left OPEN — a many-segment line. Never filled: a fill on an unclosed run
    /// paints a phantom chord between the last and first point
    /// (annotationCreationCommit.js:270-273).
    /// </summary>
    public const string TypePolyline = "polyline";

    public const string TypeFreehand = "freehand";
    public const string TypeHighlighter = "highlighter";
    public const string TypeText = "text";
    public const string TypeEmoji = "emoji";
    public const string TypeStep = "step";
    public const string TypeSpotlight = "spotlight";
    public const string TypeImage = "image";
    public const string TypeCallout = "callout";

    /// <summary>
    /// A re-editable redaction: a rectangle filled with the effected crop of the source
    /// underneath. Nothing is baked into the source bitmap — the mark can be moved,
    /// resized, restyled or deleted at any time, and <c>Flatten()</c> bakes it on export
    /// like every other annotation. It replaces Survey's two separate Pixelate and Blur
    /// tools: those are two of its four styles.
    /// </summary>
    public const string TypeRedact = "redact";

    /// <summary>
    /// A zoomed callout: a rounded bubble filled with a piece of the source blown up.
    /// <c>Rect</c> is the bubble; <c>Points[0]</c> is the point of the picture it is
    /// looking at, which is why the bubble can be dragged away from what it shows.
    /// </summary>
    public const string TypeMagnifier = "magnifier";

    public string Type { get; set; } = "";

    /// <summary>Geometry points: arrow/line = [from, to]; curved arrow = [from, control, to];
    /// freehand/highlighter = the polyline points; text/emoji/step = [topLeft].</summary>
    public double[][]? Points { get; set; }
    public bool? PolylineCurved { get; set; }
    public PolylineControls[]? PolylineCurveControls { get; set; }
    public CloudVertexFit? CloudFit { get; set; }

    /// <summary>[x, y, w, h] for rectangles, ellipses, the spotlight hole and image annotations.</summary>
    public double[]? Rect { get; set; }

    /// <summary>[w, h] of the image at spotlight creation time (the dim layer's outer bounds).</summary>
    public double[]? Outer { get; set; }

    /// <summary>"#AARRGGBB". For highlighter strokes this includes the baked-in alpha.</summary>
    public string? Color { get; set; }

    public double? Thickness { get; set; }

    /// <summary>
    /// Freehand / highlighter only: the ink pen's height:width ratio, 1 = round.
    /// Survey commits an ink resize as a SIGNED scaleX/scaleY on the path with
    /// <c>vectorEffect:'none'</c> (svgAnnotationRenderers.jsx:300-318), so a non-uniform drag
    /// makes the stroke genuinely elliptical — wider across than along. WinShot stores the
    /// SCALED points, so without this the anisotropy lived only in the live drag's transform
    /// and every rebuild (re-grab, undo/redo, restyle, reload) snapped the stroke back round.
    /// Null in projects written before it existed, which read as 1.
    /// </summary>
    public double? PenAspect { get; set; }

    // Partial eraser gestures in the same local frame as Points. Older projects have none.
    public InkCut[]? InkCuts { get; set; }
    public double? InkScale { get; set; }

    /// <summary><see cref="ShapeFillMode"/> name for rectangles/ellipses (None | Quarter | Solid).</summary>
    public string? Fill { get; set; }

    /// <summary>Independent fill color "#AARRGGBB". When set, overrides Fill-mode derivation from stroke.</summary>
    public string? FillColor { get; set; }

    /// <summary>Survey line style: solid | dashed | dotted | cloud.</summary>
    public string? LineStyle { get; set; }

    /// <summary>Survey arrowhead at the end: none | solidTriangle | vShape | openCircle | openTriangle | horizontalLine.</summary>
    public string? Head { get; set; }

    /// <summary>Optional arrowhead at the start (legacy Double arrows).</summary>
    public string? StartHead { get; set; }

    /// <summary>Survey line/arrow midpoint (point on the curve). Absent = straight.</summary>
    public double[]? Mid { get; set; }

    /// <summary>
    /// Survey's cloud `Bump` value (AppShell.jsx:2593-2624), 1..20. Only meaningful on a
    /// rectangle with lineStyle 'cloud'; absent means the 2 default, so a legacy project
    /// reloads exactly as it was saved.
    /// </summary>
    public double? CloudIntensity { get; set; }

    public string? Text { get; set; }

    public string? FontFamily { get; set; }

    /// <summary>Survey callout style.fontColor "#AARRGGBB" - independent of the border colour.</summary>
    public string? FontColor { get; set; }
    public bool? Bold { get; set; }
    public bool? Italic { get; set; }
    public bool? Underline { get; set; }
    public bool? Strike { get; set; }
    public string? Align { get; set; }

    /// <summary>Survey text box vertical align: top | middle | bottom.</summary>
    public string? VerticalAlign { get; set; }

    /// <summary><see cref="TextStyle"/> name for text annotations (Plain | Bold | Outline | Pill | Huge).</summary>
    public string? Style { get; set; }

    public double? FontSize { get; set; }

    /// <summary>Step badge number. DERIVED — recomputed from creation order after every edit.</summary>
    public int? Number { get; set; }

    /// <summary>
    /// Creation order for counters. Survey numbers a series by sorting on data.createdAt and
    /// assigning seriesStart + index (counterNumbering.js:25-65), so deleting a pin renumbers
    /// the rest. Z-order is not creation order here, hence a stamp of its own.
    /// </summary>
    public long? CreatedAt { get; set; }

    /// <summary>
    /// Counter (Step) only: which SERIES this pin belongs to. Survey numbers each series
    /// independently — pins are grouped by this id, sorted by <see cref="CreatedAt"/>, and the
    /// i-th of a group shows <c>SeriesStart + i</c> (counterNumbering.js:25-65). Null in
    /// projects written before series existed; <see cref="CounterSeries"/> buckets those
    /// together so they still read back as one running count.
    /// </summary>
    public string? SeriesId { get; set; }

    /// <summary>
    /// The first displayed number of this pin's series. Mirrored onto every pin of the series
    /// on each renumber, so any one survivor can reconstruct where the count began. Null reads
    /// as <see cref="CounterSeries.DefaultStart"/>.
    /// </summary>
    public int? SeriesStart { get; set; }

    /// <summary>Index into the project's embedded images/{n}.png entries.</summary>
    [JsonPropertyName("image")]
    public int? ImageIndex { get; set; }

    /// <summary>Z-order (AnnotationCanvas child index at save time).</summary>
    public int Z { get; set; }

    /// <summary>Accumulated TranslateTransform offset (Select-tool moves + crop shifts).</summary>
    public double Tx { get; set; }

    public double Ty { get; set; }

    /// <summary>
    /// Rotation in degrees about the annotation's own centre, clockwise positive.
    /// Absent/0 in projects written before rotation existed, which read back unrotated.
    /// </summary>
    public double Angle { get; set; }

    /// <summary>
    /// Counter (Step) only: which way the pin's pointer aims, degrees, 0 = east, clockwise.
    /// Survey's counter rotates by turning this tip, not the badge — the number stays
    /// upright. Null in older projects, which read as the 225° default.
    /// </summary>
    public double? PointerAngle { get; set; }

    /// <summary>Redaction intensity, 1–100. Meaningless for the Black Out style.</summary>
    public int? Strength { get; set; }

    /// <summary>Magnification of a magnifier callout, 1.5-8.</summary>
    public double? Zoom { get; set; }

    /// <summary>
    /// Element opacity, 0-1, for an image annotation. Every other kind carries its
    /// transparency in the alpha channel of its colour; an image has no colour to put it in.
    /// </summary>
    public double? Alpha { get; set; }

    /// <summary>
    /// A redaction's jitter seed, so its mosaic redraws identically after a move, an undo or
    /// a project reload instead of reshuffling every time it is recomputed. (Older files may
    /// also carry a "sketch" field from the removed hand-drawn toggle; the reader ignores
    /// unknown fields, so those marks simply load ruled.)
    /// </summary>
    public int? Seed { get; set; }

    /// <summary>
    /// Schema v1's separate dash field, kept for READING only. Survey's <see cref="LineStyle"/>
    /// is a superset of it (it adds cloud), so a project saved with a Dash is folded into
    /// LineStyle on load by <see cref="MigrateLegacyDash"/> and never written again.
    /// </summary>
    public string? Dash { get; set; }

    /// <summary>
    /// Folds a schema-v1 Dash into Survey's LineStyle, once, on load. Idempotent: it clears
    /// the old field, and it never overwrites a LineStyle that is already set.
    /// </summary>
    internal static void MigrateLegacyDash(AnnotationData a)
    {
        if (a.Dash is null) return;
        a.LineStyle ??= string.Equals(a.Dash, nameof(StrokeDash.Dashed), StringComparison.Ordinal)
            ? AnnotationStyle.ToStorageName(LineBorderStyle.Dashed)
            : string.Equals(a.Dash, nameof(StrokeDash.Dotted), StringComparison.Ordinal)
                ? AnnotationStyle.ToStorageName(LineBorderStyle.Dotted)
                : null;
        a.Dash = null;
    }

    /// <summary>
    /// Survey's Lock: a locked mark can be picked and copied but not moved, resized, restyled,
    /// erased or deleted until it is unlocked. Null (not written) when unlocked.
    /// </summary>
    public bool? Locked { get; set; }

    public string? Effect { get; set; }
    public int? BlurRadius { get; set; }
    public int? PixelateSize { get; set; }
    public bool? TextOnly { get; set; }
    public int[][]? TextRects { get; set; }

    public AnnotationData Clone() => (AnnotationData)MemberwiseClone();

    // ------------------------------ factory helpers used at commit time

    public static AnnotationData ForStroke(string type, IEnumerable<Point> points, Color color, double thickness) =>
        ForStroke(type, points, color, thickness, LineBorderStyle.Solid, ArrowheadStyle.None, ArrowheadStyle.None);

    public static AnnotationData ForStroke(
        string type, IEnumerable<Point> points, Color color, double thickness,
        LineBorderStyle lineStyle, ArrowheadStyle head, ArrowheadStyle startHead) => new()
    {
        Type = type,
        Points = ToArray(points),
        Color = ToHex(color),
        Thickness = thickness,
        LineStyle = lineStyle == LineBorderStyle.Solid ? null : AnnotationStyle.ToStorageName(lineStyle),
        Head = head == ArrowheadStyle.None && type != TypeArrow ? null : AnnotationStyle.ToStorageName(head),
        StartHead = startHead == ArrowheadStyle.None ? null : AnnotationStyle.ToStorageName(startHead),
    };

    public static AnnotationData ForShape(string type, Rect bounds, Color color, double thickness, ShapeFillMode fill) =>
        ForShape(type, bounds, color, thickness, fill, fillColor: null, lineStyle: LineBorderStyle.Solid);

    public static AnnotationData ForShape(
        string type, Rect bounds, Color color, double thickness, ShapeFillMode fill,
        Color? fillColor, LineBorderStyle lineStyle, double? cloudIntensity = null) => new()
    {
        Type = type,
        Rect = new[] { bounds.X, bounds.Y, bounds.Width, bounds.Height },
        Color = ToHex(color),
        Thickness = thickness,
        Fill = fill.ToString(),
        FillColor = fillColor is Color fc ? ToHex(fc) : null,
        LineStyle = lineStyle == LineBorderStyle.Solid ? null : AnnotationStyle.ToStorageName(lineStyle),
        CloudIntensity = lineStyle == LineBorderStyle.Cloud ? cloudIntensity : null,
    };

    public static AnnotationData ForCallout(
        CalloutLayout layout, string text, Color stroke, Color fill, double thickness,
        ArrowheadStyle head, LineBorderStyle lineStyle, double fontSize, string? fontFamily = null,
        Color? fontColor = null) => new()
    {
        Type = TypeCallout,
        Points = new[]
        {
            new[] { layout.Tip.X, layout.Tip.Y },
            new[] { layout.Knee.X, layout.Knee.Y },
            new[] { layout.Box.X, layout.Box.Y },
        },
        Rect = new[] { layout.Box.X, layout.Box.Y, layout.Box.Width, layout.Box.Height },
        Color = ToHex(stroke),
        FillColor = ToHex(fill),
        Thickness = thickness,
        Head = AnnotationStyle.ToStorageName(head),
        LineStyle = lineStyle == LineBorderStyle.Solid ? null : AnnotationStyle.ToStorageName(lineStyle),
        Text = text,
        FontSize = fontSize,
        FontFamily = fontFamily,
        FontColor = fontColor is Color fcol ? ToHex(fcol) : null,
    };

    /// <summary>
    /// Drops the vestigial TextStyle marker from a loaded text row, keeping its effect:
    /// "Bold" becomes the Bold flag. Idempotent.
    /// </summary>
    internal static void MigrateLegacyTextStyle(AnnotationData a)
    {
        if (string.Equals(a.Style, nameof(TextStyle.Bold), StringComparison.Ordinal))
        {
            a.Bold = true;
            a.Style = nameof(TextStyle.Plain);
        }
        else if (string.Equals(a.Style, nameof(TextStyle.Huge), StringComparison.Ordinal))
            a.Style = nameof(TextStyle.Plain);
    }

    public static AnnotationData ForText(Point topLeft, string text, TextStyle style, double fontSize, Color color) =>
        ForText(topLeft, text, style, fontSize, color, AnnotationFactory.DefaultTextFontFamily,
            bold: style == TextStyle.Bold, italic: false, underline: false, strike: false, align: "left");

    public static AnnotationData ForText(
        Point topLeft, string text, TextStyle style, double fontSize, Color color,
        string fontFamily, bool bold, bool italic, bool underline, bool strike, string align) =>
        ForText(topLeft, text, style, fontSize, color, fontFamily, bold, italic, underline, strike, align,
            verticalAlign: "top", box: null);

    public static AnnotationData ForText(
        Point topLeft, string text, TextStyle style, double fontSize, Color color,
        string fontFamily, bool bold, bool italic, bool underline, bool strike, string align,
        string verticalAlign, Rect? box,
        Color fill = default, double strokeThickness = 0, LineBorderStyle lineStyle = LineBorderStyle.Solid) => new()
    {
        Type = TypeText,
        Points = ToArray(new[] { topLeft }),
        Rect = box is Rect r ? new[] { r.X, r.Y, r.Width, r.Height } : null,
        Text = text,
        Style = style.ToString(),
        FontSize = fontSize,
        Color = ToHex(color),
        FontFamily = fontFamily,
        Bold = bold,
        Italic = italic,
        Underline = underline,
        Strike = strike,
        Align = align,
        VerticalAlign = verticalAlign == "top" ? null : verticalAlign,
        FillColor = fill.A != 0 ? ToHex(fill) : null,
        Thickness = strokeThickness > 0 ? strokeThickness : null,
        LineStyle = lineStyle == LineBorderStyle.Solid ? null : AnnotationStyle.ToStorageName(lineStyle),
    };

    public static AnnotationData ForEmoji(Point topLeft, string emoji) => new()
    {
        Type = TypeEmoji,
        Points = ToArray(new[] { topLeft }),
        Text = emoji,
    };

    /// <summary>
    /// A polygon or polyline. Geometry lives in <see cref="Points"/> in absolute content
    /// coordinates, like an arrow's endpoints — not in <see cref="Rect"/>, because a poly
    /// shape's box is derived from its vertices and storing both would let them disagree.
    /// </summary>
    public static AnnotationData ForPoly(
        string type, IEnumerable<Point> points, Color color, double thickness,
        LineBorderStyle lineStyle) => new()
    {
        Type = type,
        Points = ToArray(points),
        Color = ToHex(color),
        Thickness = thickness,
        LineStyle = lineStyle == LineBorderStyle.Solid ? null : AnnotationStyle.ToStorageName(lineStyle),
    };

    public static AnnotationData ForStep(
        Point topLeft, int number, Color color, double thickness, long createdAt = 0,
        string? seriesId = null, int? seriesStart = null) => new()
    {
        Type = TypeStep,
        Points = ToArray(new[] { topLeft }),
        Number = number,
        CreatedAt = createdAt,
        SeriesId = seriesId,
        SeriesStart = seriesStart,
        Color = ToHex(color),
        Thickness = thickness,
        PointerAngle = CounterGeometry.DefaultPointerAngle,
    };

    public static AnnotationData ForSpotlight(Size outer, Rect hole)
    {
        var layout = SpotlightLayout.Calculate(outer, hole);
        return new AnnotationData
        {
            Type = TypeSpotlight,
            Outer = new[] { layout.Outer.Width, layout.Outer.Height },
            Rect = new[] { layout.Hole.X, layout.Hole.Y, layout.Hole.Width, layout.Hole.Height },
        };
    }

    public static AnnotationData ForImage(Rect bounds) => new()
    {
        Type = TypeImage,
        Rect = new[] { bounds.X, bounds.Y, bounds.Width, bounds.Height },
    };

    public static AnnotationData ForRedaction(Rect bounds, RedactStyle style, int strength, int seed) => new()
    {
        Type = TypeRedact,
        Rect = new[] { bounds.X, bounds.Y, bounds.Width, bounds.Height },
        Style = style.ToString(),
        Strength = Redaction.ClampStrength(strength),
        Seed = seed,
    };

    /// <summary>A zoomed callout over <paramref name="focus"/>, drawn inside <paramref name="bounds"/>.</summary>
    public static AnnotationData ForMagnifier(
        Rect bounds, Point focus, double scale, Color border, double thickness) => new()
    {
        Type = TypeMagnifier,
        Rect = new[] { bounds.X, bounds.Y, bounds.Width, bounds.Height },
        Points = ToArray(new[] { focus }),
        Zoom = MagnifierLayout.ClampScale(scale),
        Color = ToHex(border),
        Thickness = thickness,
    };

    private static double[][] ToArray(IEnumerable<Point> points) =>
        points.Select(p => new[] { p.X, p.Y }).ToArray();

    private static string ToHex(Color c) => $"#{c.A:X2}{c.R:X2}{c.G:X2}{c.B:X2}";
}

/// <summary>Root object of annotations.json (schema v1).</summary>
internal sealed class ProjectDocument
{
    public int Version { get; set; } = 1;
    public List<AnnotationData> Annotations { get; set; } = new();
    /// <summary>Expanded-canvas fill mode: Auto | Transparent | White | Black | Custom (legacy Dark maps to Custom #181A20).</summary>
    public string? CanvasFillMode { get; set; }
    /// <summary>Remembered custom expanded-canvas fill hex ("#RRGGBB").</summary>
    public string? CanvasFillCustomColor { get; set; }
}

/// <summary>
/// Reads and writes the non-destructive .winshot project format: a ZIP archive
/// containing source.png (the current source bitmap, including any baked
/// blur/pixelate/crop), annotations.json (schema v1) and images/{n}.png entries
/// for embedded image annotations. Also rebuilds the live WPF elements from the
/// parsed data and decodes external image files for the multi-image feature.
/// </summary>
internal static class ProjectSerializer
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        WriteIndented = true,
    };

    private static AnnotationData NormalizeConceal(AnnotationData annotation)
    {
        if (annotation.Type != AnnotationData.TypeRedact) return annotation;
        var mark = annotation.Clone();
        if (mark.BlurRadius is int radius) mark.BlurRadius = Math.Clamp(radius, 1, 64);
        if (mark.PixelateSize is int size) mark.PixelateSize = Math.Clamp(size, 2, 64);
        if (Redaction.Mode(mark) == RedactStyle.Erase || mark.TextOnly == true)
            Redaction.SetMode(mark, Redaction.Mode(mark), mark.TextOnly == true);
        if (mark.TextOnly == true && mark.TextRects is not null && mark.Rect is { Length: >= 4 } rect)
        {
            var local = new SD.Rectangle(0, 0, (int)Math.Clamp(Math.Round(rect[2]), 0, int.MaxValue),
                (int)Math.Clamp(Math.Round(rect[3]), 0, int.MaxValue));
            mark.TextRects = Redaction.Masks(mark, local)
                .Select(r => new[] { r.X, r.Y, r.Width, r.Height }).ToArray();
        }
        return mark;
    }

    /// <summary>Writes a project file, replacing any existing file at <paramref name="path"/>.</summary>
    public static void Save(string path, SD.Bitmap source, ProjectDocument doc, IReadOnlyList<BitmapSource> images)
    {
        string? dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir))
            Directory.CreateDirectory(dir);

        using var fs = new FileStream(path, FileMode.Create, FileAccess.Write);
        using var zip = new ZipArchive(fs, ZipArchiveMode.Create);

        // PNG payloads are already deflate-compressed; storing them avoids double work.
        var sourceEntry = zip.CreateEntry("source.png", CompressionLevel.NoCompression);
        using (var ms = new MemoryStream())
        {
            source.Save(ms, SD.Imaging.ImageFormat.Png);
            ms.Position = 0;
            using var es = sourceEntry.Open();
            ms.CopyTo(es);
        }

        var jsonEntry = zip.CreateEntry("annotations.json", CompressionLevel.Optimal);
        using (var es = jsonEntry.Open())
        {
            byte[] json = JsonSerializer.SerializeToUtf8Bytes(new ProjectDocument
            {
                Version = doc.Version,
                Annotations = doc.Annotations.Select(NormalizeConceal).ToList(),
                CanvasFillMode = doc.CanvasFillMode,
                CanvasFillCustomColor = doc.CanvasFillCustomColor,
            }, JsonOptions);
            es.Write(json, 0, json.Length);
        }

        for (int i = 0; i < images.Count; i++)
        {
            var entry = zip.CreateEntry($"images/{i}.png", CompressionLevel.NoCompression);
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(images[i]));
            using var ms = new MemoryStream();
            encoder.Save(ms);
            ms.Position = 0;
            using var es = entry.Open();
            ms.CopyTo(es);
        }
    }

    /// <summary>
    /// Reads a project file. Throws (InvalidDataException, JsonException, …) on any
    /// malformed content; the caller decides how to surface the failure. The returned
    /// bitmap is owned by the caller.
    /// </summary>
    public static (SD.Bitmap Source, ProjectDocument Doc, List<BitmapSource> Images) Load(string path)
    {
        using var zip = ZipFile.OpenRead(path);

        var sourceEntry = zip.GetEntry("source.png")
            ?? throw new InvalidDataException("Project is missing source.png.");
        SD.Bitmap source;
        using (var ms = CopyToMemory(sourceEntry))
        using (var decoded = new SD.Bitmap(ms))
            source = new SD.Bitmap(decoded); // copy once more to detach from the stream

        try
        {
            var jsonEntry = zip.GetEntry("annotations.json")
                ?? throw new InvalidDataException("Project is missing annotations.json.");
            ProjectDocument doc;
            using (var ms = CopyToMemory(jsonEntry))
                doc = JsonSerializer.Deserialize<ProjectDocument>(ms.ToArray(), JsonOptions)
                    ?? throw new InvalidDataException("annotations.json is empty.");
            if (doc.Version != 1)
                throw new InvalidDataException($"Unsupported project version {doc.Version}.");
            doc.Annotations = doc.Annotations.Select(NormalizeConceal).ToList();

            int maxIndex = doc.Annotations
                .Where(a => a.ImageIndex is not null)
                .Select(a => a.ImageIndex!.Value)
                .DefaultIfEmpty(-1)
                .Max();
            var images = new List<BitmapSource>();
            for (int i = 0; i <= maxIndex; i++)
            {
                var entry = zip.GetEntry($"images/{i}.png")
                    ?? throw new InvalidDataException($"Project is missing images/{i}.png.");
                using var ms = CopyToMemory(entry);
                var frame = BitmapFrame.Create(ms, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
                if (frame.CanFreeze) frame.Freeze();
                images.Add(frame);
            }
            return (source, doc, images);
        }
        catch
        {
            source.Dispose();
            throw;
        }
    }

    /// <summary>
    /// Rebuilds the live canvas element for one annotation, positioned in content
    /// coordinates (the caller applies the translate offset and adds it to the canvas).
    /// Throws InvalidDataException on malformed or unknown entries.
    /// </summary>
    /// <param name="source">
    /// The current source bitmap, needed only to repaint a redaction or a magnifier from the
    /// pixels it covers. Null yields a flat black redaction, which is the safe failure: a
    /// redaction that cannot find its pixels must never come back transparent.
    /// </param>
    public static UIElement CreateElement(
        AnnotationData a, IReadOnlyList<BitmapSource> images, SD.Bitmap? source = null)
    {
        // Schema v1 wrote the dash as its own field; Survey's LineStyle is a superset of it.
        AnnotationData.MigrateLegacyDash(a);
        switch (a.Type)
        {
            case AnnotationData.TypeRedact:
            {
                var bounds = RequireRect(a);
                var redaction = new Shapes.Rectangle { Width = bounds.Width, Height = bounds.Height };
                SetPos(redaction, bounds.TopLeft);
                AnnotationFactory.PaintRedaction(redaction, source, bounds, a);
                return redaction;
            }
            case AnnotationData.TypeMagnifier:
            {
                var bounds = RequireRect(a);
                var pts = RequirePoints(a, 1);
                return AnnotationFactory.CreateMagnifier(
                    bounds, pts[0], a.Zoom ?? MagnifierLayout.DefaultScale,
                    RequireColor(a), RequireThickness(a), source);
            }
            case AnnotationData.TypeArrow:
            case AnnotationData.TypeCurvedArrow:
            {
                bool curved = a.Type == AnnotationData.TypeCurvedArrow;
                var pts = RequirePoints(a, curved ? 3 : 2);
                double t = RequireThickness(a);
                var brush = new SolidColorBrush(RequireColor(a));
                var (end, start) = AnnotationStyle.HeadsFrom(a);
                bool thin = AnnotationFactory.ParseArrowStyle(a.Style) == ArrowStyle.Thin;
                var path = new Shapes.Path
                {
                    Stroke = brush,
                    Fill = brush,
                    StrokeThickness = t,
                    StrokeLineJoin = PenLineJoin.Round,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    Data = curved
                        ? AnnotationFactory.CurvedArrowGeometry(pts[0], pts[1], pts[2], t)
                        : AnnotationFactory.ArrowGeometry(
                            pts[0], pts[1], t, end, start, thin, LineCurve.ParseMid(a.Mid)),
                };
                AnnotationFactory.ApplyDash(path, AnnotationStyle.LineStyleFrom(a));
                return path;
            }
            case AnnotationData.TypeLine:
            {
                var pts = RequirePoints(a, 2);
                var mid = LineCurve.ParseMid(a.Mid);
                var line = new Shapes.Path
                {
                    Stroke = new SolidColorBrush(RequireColor(a)),
                    StrokeThickness = RequireThickness(a),
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    StrokeLineJoin = PenLineJoin.Round,
                    Data = AnnotationFactory.LineGeometry(pts[0], pts[1], mid),
                };
                AnnotationFactory.ApplyDash(line, AnnotationStyle.LineStyleFrom(a));
                return line;
            }
            case AnnotationData.TypePolygon:
            case AnnotationData.TypePolyline:
            {
                bool closed = a.Type == AnnotationData.TypePolygon;
                var run = RequirePoints(a, closed ? PolyDraft.PolygonMinPoints : PolyDraft.PolylineMinPoints);
                var ink = RequireColor(a);
                var polyFill = AnnotationStyle.FillColorFrom(a, ink);
                var poly = AnnotationFactory.CreatePolyShape(
                    run, closed, ink,
                    closed && polyFill.A != 0 ? polyFill : Colors.Transparent,
                    RequireThickness(a), AnnotationStyle.LineStyleFrom(a),
                    a.CloudIntensity ?? CloudPath.DefaultIntensity, a.PolylineCurved == true, a.CloudFit, a.PolylineCurveControls);
                if (closed && polyFill.A == 0)
                    poly.Fill = ShapeFillBrush.CreateFromName(a.Fill, ink);
                return poly;
            }
            case AnnotationData.TypeRectangle:
            case AnnotationData.TypeEllipse:
            {
                var bounds = RequireRect(a);
                var color = RequireColor(a);
                var fillColor = AnnotationStyle.FillColorFrom(a, color);
                var lineStyle = AnnotationStyle.LineStyleFrom(a);
                var shape = AnnotationFactory.CreateBoxShape(
                    a.Type, bounds, color,
                    fillColor.A == 0 ? Colors.Transparent : fillColor,
                    RequireThickness(a), lineStyle,
                    a.CloudIntensity ?? CloudPath.DefaultIntensity);
                if (fillColor.A == 0)
                    shape.Fill = ShapeFillBrush.CreateFromName(a.Fill, color);
                return shape;
            }
            case AnnotationData.TypeCallout:
            {
                var pts = RequirePoints(a, 3);
                var box = RequireRect(a);
                var layout = CalloutLayout.FromParts(pts[0], pts[1], box);
                var stroke = RequireColor(a);
                var fill = a.FillColor is string hex && AnnotationStyle.TryParseHex(hex, out var fc)
                    ? fc
                    : Color.FromArgb(0, 255, 255, 255);
                var (head, _) = AnnotationStyle.HeadsFrom(a);
                double fontSize = a.FontSize is double fs && fs > 0 ? fs : CalloutLayout.DefaultFontSize;
                layout = layout.WithDescender(fontSize * CalloutLayout.DescenderRatio);
                Color? fontColor = a.FontColor is string fch && AnnotationStyle.TryParseHex(fch, out var fcc)
                    ? fcc
                    : null;
                return AnnotationFactory.CreateCallout(
                    layout, a.Text ?? "", stroke, fill, RequireThickness(a),
                    head, AnnotationStyle.LineStyleFrom(a), fontSize, a.FontFamily, fontColor,
                    a.CloudIntensity ?? AnnotationFactory.DefaultTextCloudIntensity);
            }
            case AnnotationData.TypeFreehand:
            case AnnotationData.TypeHighlighter:
            {
                var pts = RequirePoints(a, 1);
                return AnnotationFactory.CreateInk(
                    pts, RequireColor(a), RequireThickness(a),
                    highlighter: a.Type == AnnotationData.TypeHighlighter,
                    penAspect: a.PenAspect ?? 1, cuts: a.InkCuts, scale: a.InkScale ?? 1);
            }
            case AnnotationData.TypeText:
            {
                var pts = RequirePoints(a, 1);
                string text = a.Text
                    ?? throw new InvalidDataException("Text annotation is missing its text.");
                if (a.FontSize is not double fontSize || fontSize <= 0)
                    throw new InvalidDataException("Text annotation is missing its font size.");
                // Legacy rows carry the removed Plain/Bold/Outline/Pill/Huge enum. Survey has
                // no such field, so fold a stored "Bold" into the real Bold flag once, here,
                // and nothing downstream ever sees it (a stored "Huge" already carries its
                // enlarged FontSize, so only the marker has to go).
                AnnotationData.MigrateLegacyTextStyle(a);
                Enum.TryParse(a.Style, out TextStyle style); // unknown style → Plain
                Rect? box = a.Rect is { Length: >= 4 } r
                    ? new Rect(r[0], r[1], r[2], r[3])
                    : null;
                var stroke = RequireColor(a);
                var fill = AnnotationStyle.FillColorFrom(a, stroke);
                var label = AnnotationFactory.CreateStyledTextLabel(
                    text, new SolidColorBrush(AnnotationStyle.TextGlyphColor(a, stroke)), fontSize, style,
                    a.FontFamily ?? AnnotationFactory.DefaultTextFontFamily, a.Bold == true,
                    a.Italic == true, a.Underline == true, a.Strike == true,
                    AnnotationFactory.ParseAlign(a.Align), a.VerticalAlign,
                    box?.Width, box?.Height, fill, a.Thickness ?? 0, AnnotationStyle.LineStyleFrom(a),
                    new SolidColorBrush(stroke), a.CloudIntensity ?? AnnotationFactory.DefaultTextCloudIntensity);
                SetPos(label, pts[0]);
                return label;
            }
            case AnnotationData.TypeEmoji:
            {
                var pts = RequirePoints(a, 1);
                string emoji = a.Text
                    ?? throw new InvalidDataException("Emoji annotation is missing its text.");
                var label = AnnotationFactory.CreateEmojiLabel(emoji);
                SetPos(label, pts[0]);
                return label;
            }
            case AnnotationData.TypeStep:
            {
                var pts = RequirePoints(a, 1);
                int number = a.Number
                    ?? throw new InvalidDataException("Step annotation is missing its number.");
                bool letters = string.Equals(a.Style, "Letter", StringComparison.Ordinal);
                var badge = AnnotationFactory.CreateStepBadge(
                    number, RequireColor(a), RequireThickness(a), letters,
                    a.PointerAngle ?? CounterGeometry.DefaultPointerAngle);
                SetPos(badge, pts[0]);
                return badge;
            }
            case AnnotationData.TypeSpotlight:
            {
                var hole = RequireRect(a);
                if (a.Outer is not { Length: >= 2 } outer || outer[0] <= 0 || outer[1] <= 0)
                    throw new InvalidDataException("Spotlight annotation is missing its outer size.");
                return AnnotationFactory.CreateSpotlight(new Size(outer[0], outer[1]), hole);
            }
            case AnnotationData.TypeImage:
            {
                var bounds = RequireRect(a);
                int index = a.ImageIndex
                    ?? throw new InvalidDataException("Image annotation is missing its image index.");
                if (index < 0 || index >= images.Count)
                    throw new InvalidDataException($"Image annotation index {index} is out of range.");
                var img = new Image
                {
                    Source = images[index],
                    Width = bounds.Width,
                    Height = bounds.Height,
                    Stretch = Stretch.Fill,
                };
                RenderOptions.SetBitmapScalingMode(img, BitmapScalingMode.HighQuality);
                // An image is the one mark with no colour to carry its transparency in.
                if (a.Alpha is double alpha) img.Opacity = Math.Clamp(alpha, 0, 1);
                SetPos(img, bounds.TopLeft);
                return img;
            }
            default:
                throw new InvalidDataException($"Unknown annotation type '{a.Type}'.");
        }
    }

    /// <summary>
    /// Decodes an image file into a frozen BitmapSource for use as an image annotation.
    /// Use the installed WIC codecs first, then GDI+.
    /// Returns null (and logs) when the file is not a decodable image.
    /// </summary>
    public static BitmapSource? LoadImageFile(string path)
    {
        try
        {
            using var fs = File.OpenRead(path);
            var frame = BitmapFrame.Create(fs, BitmapCreateOptions.None, BitmapCacheOption.OnLoad);
            if (frame.CanFreeze) frame.Freeze();
            return frame;
        }
        catch (Exception wicEx)
        {
            try
            {
                using var stream = File.OpenRead(path);
                if (LosslessWebp.TryRead(stream) is { } webp)
                    return webp;
                stream.Position = 0;
                using var bitmap = new SD.Bitmap(stream);
                using var argb = bitmap.Clone(new SD.Rectangle(SD.Point.Empty, bitmap.Size),
                    SD.Imaging.PixelFormat.Format32bppArgb);
                return CaptureService.ToBitmapSource(argb);
            }
            catch (Exception ex)
            {
                Log.Error($"Failed to decode image file: {path}", new AggregateException(wicEx, ex));
                return null;
            }
        }
    }

    // ------------------------------------------------------------- helpers

    private static MemoryStream CopyToMemory(ZipArchiveEntry entry)
    {
        var ms = new MemoryStream();
        using (var es = entry.Open())
            es.CopyTo(ms);
        ms.Position = 0;
        return ms;
    }

    private static void SetPos(UIElement element, Point p)
    {
        Canvas.SetLeft(element, p.X);
        Canvas.SetTop(element, p.Y);
    }

    private static Point[] RequirePoints(AnnotationData a, int count)
    {
        if (a.Points is null || a.Points.Length < count || a.Points.Any(p => p is null || p.Length < 2))
            throw new InvalidDataException($"Annotation '{a.Type}' needs at least {count} point(s).");
        return a.Points.Select(p => new Point(p[0], p[1])).ToArray();
    }

    private static Rect RequireRect(AnnotationData a)
    {
        if (a.Rect is not { Length: >= 4 } r || r[2] < 0 || r[3] < 0)
            throw new InvalidDataException($"Annotation '{a.Type}' has an invalid rect.");
        return new Rect(r[0], r[1], r[2], r[3]);
    }

    private static Color RequireColor(AnnotationData a)
    {
        string hex = a.Color
            ?? throw new InvalidDataException($"Annotation '{a.Type}' is missing its color.");
        return ColorConverter.ConvertFromString(hex) is Color c
            ? c
            : throw new InvalidDataException($"Annotation '{a.Type}' has an invalid color '{hex}'.");
    }

    private static double RequireThickness(AnnotationData a) =>
        a.Thickness is double t && t > 0
            ? t
            : throw new InvalidDataException($"Annotation '{a.Type}' is missing its thickness.");

}
