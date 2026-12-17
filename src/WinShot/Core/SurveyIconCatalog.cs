using System.Windows;
using System.Windows.Media;

namespace WinShot.Core;

/// <summary>Survey's native grids, including the highlighter and the counter's cutout.
/// Parse each glyph on first use. Only frozen media objects leave the catalog.</summary>
internal static class SurveyIconCatalog
{
    internal readonly record struct Part(Geometry Geometry, double Width = 1.5, bool Fill = false,
        double Opacity = 1, PenLineCap Cap = PenLineCap.Round, bool Dashed = false, Transform? Transform = null);

    internal sealed class Icon(double width, double height, Part[] parts)
    {
        public ReadOnlySpan<Part> Parts => parts;
        public Transform DefaultTransform { get; } = Fit(width, height, new Size(16, 16));
        public Transform TransformFor(Size size) => size.Width == 16 && size.Height == 16
            ? DefaultTransform : Fit(width, height, size);

        private static Transform Fit(double w, double h, Size size)
        {
            double scale = Math.Min(size.Width / w, size.Height / h);
            return Freeze(new MatrixTransform(scale, 0, 0, scale,
                (size.Width - w * scale) / 2, (size.Height - h * scale) / 2));
        }
    }

    private static readonly Dictionary<string, Icon> Cache = new(StringComparer.Ordinal);

    internal static Icon Get(string name)
    {
        lock (Cache)
        {
            if (!Cache.TryGetValue(name, out var icon))
                Cache.Add(name, icon = Create(name));
            return icon;
        }
    }

    private static T Freeze<T>(T value) where T : Freezable
    {
        if (!value.IsFrozen) value.Freeze();
        return value;
    }

    private static readonly Transform Small = Freeze(new ScaleTransform(.93, .93, 12, 12));
    private static readonly Transform Eraser = Freeze(new RotateTransform(225, 12, 12));
    private static readonly Transform Undo = Freeze(new MatrixTransform(-1, 0, 0, -1, 24.5, 22.5));
    private static readonly Transform Redo = Freeze(new MatrixTransform(1, 0, 0, -1, -.5, 22.5));
    private static readonly Transform Text = Freeze(new MatrixTransform(.9, 0, 0, .9, 1.2, -.85));

    private static Geometry Path(string data) => Freeze(Geometry.Parse(data));
    private static Geometry Circle(double x, double y, double r) => Freeze(new EllipseGeometry(new Point(x, y), r, r));
    private static Geometry Box(double x, double y, double w, double h, double r) =>
        Freeze(new RectangleGeometry(new Rect(x, y, w, h), r, r));

    private static Geometry Counter(string outline, string digit)
    {
        var number = Geometry.Parse(digit).Clone();
        number.Transform = new ScaleTransform(1.35, 1.35, 463.64, 491.04);
        return Freeze(new GeometryGroup { FillRule = FillRule.EvenOdd, Children = { Path(outline), number } });
    }

    private static Icon Create(string name) => name switch
    {
        "Cursor" => new(24, 24, [
            new(Path("M9.80282 4.62973L15.8364 6.99069C19.3164 8.35243 21.0564 9.03329 20.9987 10.1133C20.941 11.1934 19.1251 11.6886 15.4933 12.6791C14.412 12.974 13.8713 13.1215 13.4964 13.4963C13.1215 13.8712 12.9741 14.4119 12.6791 15.4933C11.6887 19.125 11.1934 20.9409 10.1134 20.9986C9.03335 21.0563 8.35249 19.3163 6.99075 15.8363L4.62979 9.80276C3.20411 6.15934 2.49127 4.33764 3.41448 3.41442C4.3377 2.49121 6.15941 3.20405 9.80282 4.62973Z"))]),
        "Pen" => new(24, 24, [
            new(Path("M21.174 6.812a1 1 0 0 0-3.986-3.987L3.842 16.174a2 2 0 0 0-.5.83l-1.321 4.352a.5.5 0 0 0 .623.622l4.353-1.32a2 2 0 0 0 .83-.497z"), 1.613, Transform: Small),
            new(Path("m15 5 4 4"), 1.613, Transform: Small)]),
        "Pan" => new(24, 24, [
            new(Path("M7.84051 13.4813V4.98823C7.84051 4.1585 8.50582 3.48586 9.32652 3.48586C10.1472 3.48586 10.8125 4.15828 10.8125 4.98802M10.8125 9.97422V3.50238C10.8125 2.67264 11.4778 2 12.2986 2C13.1193 2 13.7846 2.67264 13.7846 3.50238V11.0057M13.7846 5.47656C13.7846 4.64306 14.4836 3.9678 15.308 3.9678C16.1324 3.9678 16.8008 4.64348 16.8008 5.47699V11.9989M16.8008 7.51562C16.8008 6.69224 17.461 6.02157 18.2754 6.02157C19.0898 6.02157 19.75 6.68905 19.75 7.51243V16.1246C19.75 17.1574 19.3743 18.3101 18.2322 19.6845C17.9 20.083 17.45 20.5 17 20.8M7.84051 8.85627C7.00785 9.63725 4.99016 11.6991 4.43639 12.8432C3.88262 13.9873 4.7059 15.3388 5.05201 15.8682L7.84008 19.5755C8.25 20.15 8.6 20.55 9 20.8C10.6 21.55 15.25 21.55 17 20.8"))]),
        "Highlighter" => new(128, 128, [
            new(Path("M93 16.8 Q94.8 16.8 96.6 18.6 L112.5 34.5 Q116.2 38.2 112.8 42.3 L63.3 102.1 Q60.3 105.7 55.9 103 L52 100.6 Q46 96.9 37 103 L31 110 Q30 110 29.2 109.7 L15.5 102.8 L27 92 Q34 85 29.2 77.2 L27.1 73.9 Q24.5 69.2 29 65.4 L90.1 17.7 Q91.6 16.7 93 16.8Z"), 8),
            new(Path("M40.7 55.5L70.4 90.1"), 8, Cap: PenLineCap.Flat),
            new(Path("M27 92L37 103"), 8, Cap: PenLineCap.Flat)]),
        "DrawGroup" => new(24, 24, [
            new(Path("M12 3H5a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7")),
            new(Path("M18.375 2.625a1 1 0 0 1 3 3l-9.013 9.014a2 2 0 0 1-.853.505l-2.873.84a.5.5 0 0 1-.62-.62l.84-2.873a2 2 0 0 1 .506-.852z"))]),
        "Shapes" => new(24, 24, [
            new(Circle(6.7,6.7,4.16)),
            new(Box(13.55,4.75,7.9,7.9,1)),
            new(Path("M11 14.2 15.75 21.45 6.25 21.45Z"))]),
        "TextGroup" => new(24, 24, [
            new(Path("M3 7V5a2 2 0 0 1 2-2h2")),
            new(Path("M17 3h2a2 2 0 0 1 2 2v2")),
            new(Path("M21 17v2a2 2 0 0 1-2 2h-2")),
            new(Path("M7 21H5a2 2 0 0 1-2-2v-2")),
            new(Path("M7 8h8")),
            new(Path("M7 12h10")),
            new(Path("M7 16h6"))]),
        "TextBox" => new(24, 24, [
            new(Path("M9 9H15")),
            new(Path("M12 15L12 9")),
            new(Path("M6 4C6 5.10457 5.10457 6 4 6C2.89543 6 2 5.10457 2 4C2 2.89543 2.89543 2 4 2C5.10457 2 6 2.89543 6 4Z")),
            new(Path("M6 20C6 21.1046 5.10457 22 4 22C2.89543 22 2 21.1046 2 20C2 18.8954 2.89543 18 4 18C5.10457 18 6 18.8954 6 20Z")),
            new(Path("M22 4C22 5.10457 21.1046 6 20 6C18.8954 6 18 5.10457 18 4C18 2.89543 18.8954 2 20 2C21.1046 2 22 2.89543 22 4Z")),
            new(Path("M22 20C22 21.1046 21.1046 22 20 22C18.8954 22 18 21.1046 18 20C18 18.8954 18.8954 18 20 18C21.1046 18 22 18.8954 22 20Z")),
            new(Path("M6 20H18")),
            new(Path("M18 4H6")),
            new(Path("M20 18L20 6")),
            new(Path("M4 6L4 18"))]),
        "Eraser" => new(24, 24, [
            new(Box(7,4,10,16,1.11), Transform: Eraser),
            new(Path("M7,10 L17,10"), Transform: Eraser)]),
        "Callout" => new(24, 24, [
            new(Box(6.75,2.95,14.5,11,1.22)),
            new(Path("M11.9375 6.3875H16.0625")),
            new(Path("M14 6.3875V10.5125")),
            new(Path("M9.6 13.95 2.95 21.05")),
            new(Path("M7.95 20.89 2.95 21.05 2.79 16.05"))]),
        "Rect" => new(24, 24, [
            new(Box(3,3,18,18,2))]),
        "Ellipse" => new(24, 24, [
            new(Circle(12,12,9.3))]),
        "Line" => new(24, 24, [
            new(Path("M3,21 L21,3"))]),
        "Arrow" => new(24, 24, [
            new(Path("M3,21 L21,3")),
            new(Path("M12 3h9v9"))]),
        "Polygon" => new(24, 24, [
            new(Path("M12.77 5.41 7.85 6.64")),
            new(Path("M5.67 9.12 5.01 14.74")),
            new(Path("M6.7 17.25 11.66 18.57")),
            new(Path("M14.93 17.6 17.89 14.32")),
            new(Path("M18.24 11.09 15.7 6.66")),
            new(Circle(14.71,4.92,2)),
            new(Circle(5.91,7.13,2)),
            new(Circle(4.77,16.73,2)),
            new(Circle(13.59,19.08,2)),
            new(Circle(19.23,12.83,2))]),
        "Polyline" => new(24, 24, [
            new(Path("M5.52 16.49 8.34 9.68")),
            new(Path("M10.67 9.07 12.61 10.59")),
            new(Path("M15.45 10.28 17.98 7.2")),
            new(Circle(4.75,18.34,2)),
            new(Circle(9.1,7.83,2)),
            new(Circle(14.18,11.82,2)),
            new(Circle(19.25,5.66,2))]),
        "ArrowBothEnds" => new(24, 24, [
            new(Path("M4,12 H20 M9,7 L4,12 L9,17 M15,7 L20,12 L15,17"))]),
        "Counter" => new(936, 934, [
            new(Counter("M16.64 14.53C32.51 16.06 48.52 16.04 64.42 17.17C84.3 18.58 104.24 19.47 124.15 20.54C172.46 23.14 221 24.9 269.21 28.79C311.2 32.18 353.46 32.81 395.47 35.77C437.49 38.73 479.63 39.7 521.62 43C562.5 46.22 604.72 56.56 642.66 72C785.02 129.91 889.46 257.4 913.66 410.03C920.35 452.22 920.36 494.92 915.01 537.24C910.4 573.68 901 610.28 886.95 644.23C866.32 694.11 836.9 740.48 799.81 779.75C766.71 814.79 728.26 842.48 686.57 866.19C659.41 881.64 629.18 892.19 599.35 900.86C567.56 910.1 535.15 914.56 502.15 916.64C334.46 927.2 173.19 832.76 94.22 686.11C70.5 642.04 55.77 594.61 47.28 545.43C41.58 512.41 41.99 478.36 39.82 444.99C35.52 379.05 33.34 312.95 28.8 247.02C25.11 193.32 22.63 139.51 19.72 85.75C18.82 69.26 17.52 52.77 16.94 36.26C16.7 29.6 14.39 20.75 16.64 14.53Z",
                "M541.49 329.78C536.4 328.3 530.52 329 525.17 329C515.21 329 505.26 329 495.3 329C489.24 329 479.66 327.71 474.01 329.26C470.59 330.19 466.96 333.66 464.05 335.64C458.12 339.69 452.06 343.55 446.13 347.59C435.1 355.08 423.64 361.97 412.61 369.5C403.86 375.47 395.05 381.87 385.78 386.94C385.78 406.85 385.78 426.75 385.78 446.65C393.27 443.86 400.07 438.12 406.82 433.78C421.4 424.42 435.9 415.01 450.5 405.7C456.22 402.06 468.28 392.51 474.24 391.72C474.24 478.84 474.24 565.96 474.24 653.07C488.94 653.19 503.64 653.1 518.34 653.1C525.69 653.1 534.5 654.36 541.49 652.31C541.49 544.8 541.49 437.29 541.49 329.78Z"), Width: 0, Fill: true)]),
        "Undo" => new(24, 24, [
            new(Path("M15,14 H10 C6.68629,14 4,11.3137 4,8 C4,4.68629 6.68629,2 10,2 H15"), Transform: Undo),
            new(Path("M15,14 V19 L21,14 L15,9 V14 Z"), Fill: true, Transform: Undo)]),
        "Redo" => new(24, 24, [
            new(Path("M15,14 H10 C6.68629,14 4,11.3137 4,8 C4,4.68629 6.68629,2 10,2 H15"), Transform: Redo),
            new(Path("M15,14 V19 L21,14 L15,9 V14 Z"), Fill: true, Transform: Redo)]),
        "Eyedropper" => new(24, 24, [
            new(Path("M14.6,2.9 a3,3 0 0 1 4.3,4.2 l-2,2 1.1,1.1 a1.6,1.6 0 0 1 0,2.3 l-0.6,0.6 a1.6,1.6 0 0 1 -2.3,0 L9.7,8.6 a1.6,1.6 0 0 1 0,-2.3 l0.6,-0.6 a1.6,1.6 0 0 1 2.3,0 l1.1,1.1 Z")),
            new(Path("M11.6,10.5 L4.6,17.5 3.5,21.2 7.2,20.1 14.2,13.1"))]),
        "Effects" => new(24, 24, [
            new(Path("M3.48,7.72 A3,3 0 0 1 7.72,3.48 L20.94,18.26 A1.9,1.9 0 0 1 18.26,20.94 Z")),
            new(Path("M7.28,11.12 L11.12,7.28")),
            new(Path("M16.5,2.3 V6.7 M14.3,4.5 H18.7")),
            new(Path("M20.6,8.8 V12 M19,10.4 H22.2")),
            new(Path("M5.6,15.2 V18.4 M4,16.8 H7.2"))]),
        "Pixelate" => new(24, 24, [
            new(Box(3.2,3.2,4.6,4.6,0), Width: 0, Fill: true),
            new(Box(16.2,3.2,4.6,4.6,0), Width: 0, Fill: true),
            new(Box(9.7,9.7,4.6,4.6,0), Width: 0, Fill: true),
            new(Box(3.2,16.2,4.6,4.6,0), Width: 0, Fill: true),
            new(Box(16.2,16.2,4.6,4.6,0), Width: 0, Fill: true)]),
        "Magnifier" => new(24, 24, [
            new(Circle(11,11,8)),
            new(Path("M20,20 L16,16"))]),
        "Spotlight" => new(24, 24, [
            new(Path("M3.5,8.5 V5.5 a2,2 0 0 1 2,-2 h3 M15.5,3.5 h3 a2,2 0 0 1 2,2 v3 M20.5,15.5 v3 a2,2 0 0 1 -2,2 h-3 M8.5,20.5 h-3 a2,2 0 0 1 -2,-2 v-3")),
            new(Circle(12,12,3.6), Width: 0, Fill: true)]),
        "More" => new(24, 24, [
            new(Circle(12,5,1.5), Width: 0, Fill: true),
            new(Circle(12,12,1.5), Width: 0, Fill: true),
            new(Circle(12,19,1.5), Width: 0, Fill: true)]),
        "Rotate" => new(24, 24, [
            new(Path("M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8")),
            new(Path("M21 3v5h-5")),
            new(Path("M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16")),
            new(Path("M8 16H3v5"))]),
        "FlipH" => new(24, 24, [
            new(Path("M12 14v2")),
            new(Path("M12 20v2")),
            new(Path("M12 2v2")),
            new(Path("M12 8v2")),
            new(Path("M20.288 16.703A1 1 0 0 0 22 16V8a1 1 0 0 0-1.712-.703l-3.99 3.991a1 1 0 0 0-.001 1.424z")),
            new(Path("M3.712 16.703A1 1 0 0 1 2 16V8a1 1 0 0 1 1.712-.703l3.99 3.991a1 1 0 0 1 .001 1.424z"))]),
        "FlipV" => new(24, 24, [
            new(Path("M10 12H8")),
            new(Path("M16 12h-2")),
            new(Path("M22 12h-2")),
            new(Path("M4 12H2")),
            new(Path("M7.298 20.288A1 1 0 0 0 8 22h8a1 1 0 0 0 .703-1.712l-3.991-3.99a1 1 0 0 0-1.424-.001z")),
            new(Path("M7.298 3.712A1 1 0 0 1 8 2h8a1 1 0 0 1 .703 1.712l-3.991 3.99a1 1 0 0 1-1.424.001z"))]),
        "Crop" => new(24, 24, [
            new(Path("M6,2 V18 H22")),
            new(Path("M2,6 H18 V22"))]),
        "AddImage" => new(24, 24, [
            new(Path("M13,4 H5 A2,2 0 0 0 3,6 V18 A2,2 0 0 0 5,20 H19 A2,2 0 0 0 21,18 V12")),
            new(Circle(8,9,1.5)),
            new(Path("M3.5,16.5 L9,11 L15,17")),
            new(Path("M18,3 V9 M15,6 H21"))]),
        "Background" => new(24, 24, [
            new(Path("M7,3 H19 A2,2 0 0 1 21,5 V17")),
            new(Box(3,7,14,14,2))]),
        "FillNone" => new(24, 24, [
            new(Box(4,4,16,16,2))]),
        "FillQuarter" => new(24, 24, [
            new(Box(4,4,16,16,2), Width: 0, Fill: true, Opacity: 0.25),
            new(Box(4,4,16,16,2))]),
        "FillSolid" => new(24, 24, [
            new(Box(4,4,16,16,2), Width: 0, Fill: true)]),
        "Plus" => new(24, 24, [
            new(Path("M12,5 V19")),
            new(Path("M5,12 H19"))]),
        "Minus" => new(24, 24, [
            new(Path("M5,12 H19"))]),
        "ChevronDown" => new(24, 24, [
            new(Path("M6,9 L12,15 L18,9"))]),
        "Download" => new(24, 24, [
            new(Path("M21,15 V19 C21,19.5304 20.7893,20.0391 20.4142,20.4142 C20.0391,20.7893 19.5304,21 19,21 H5 C4.46957,21 3.96086,20.7893 3.58579,20.4142 C3.21071,20.0391 3,19.5304 3,19 V15")),
            new(Path("M7,10 L12,15 L17,10")),
            new(Path("M12,15 V3"))]),
        "FitPage" => new(24, 24, [
            new(Box(6,3,12,18,1.33)),
            new(Path("M9,7 H15 M9,11 H15 M9,15 H13"))]),
        "FitWidth" => new(24, 24, [
            new(Box(4,5,16,14,1.56)),
            new(Path("M7,12 H17 M7,12 L10,9 M7,12 L10,15 M17,12 L14,9 M17,12 L14,15"))]),
        "FitHeight" => new(24, 24, [
            new(Box(5,4,14,16,1.56)),
            new(Path("M12,7 V17 M12,7 L9,10 M12,7 L15,10 M12,17 L9,14 M12,17 L15,14"))]),
        "Pin" => new(24, 24, [
            new(Path("M12 17v5")),
            new(Path("M9 10.76a2 2 0 0 1-1.11 1.79l-1.78 0.9A2 2 0 0 0 5 15.24V16 a1 1 0 0 0 1 1h12a1 1 0 0 0 1-1v-0.76a2 2 0 0 0-1.11-1.79l-1.78 -0.9A2 2 0 0 1 15 10.76V7 a1 1 0 0 1 1-1 a2 2 0 0 0 0-4 H8 a2 2 0 0 0 0 4 a1 1 0 0 1 1 1 z"))]),
        "Copy" => new(24, 24, [
            new(Box(8,8,14,14,1.56)),
            new(Path("M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"))]),
        "Trash" => new(24, 24, [
            new(Path("M3 6H5H21")),
            new(Path("M8 6V4C8 3.46957 8.21071 2.96086 8.58579 2.58579C8.96086 2.21071 9.46957 2 10 2H14C14.5304 2 15.0391 2.21071 15.4142 2.58579C15.7893 2.96086 16 3.46957 16 4V6M19 6V20C19 20.5304 18.7893 21.0391 18.4142 21.4142C18.0391 21.7893 17.5304 22 17 22H7C6.46957 22 5.96086 21.7893 5.58579 21.4142C5.21071 21.0391 5 20.5304 5 20V6H19Z")),
            new(Path("M10 11V17")),
            new(Path("M14 11V17"))]),
        "Scissors" => new(24, 24, [
            new(Circle(6,6,3)),
            new(Path("M8.12 8.12 12 12")),
            new(Path("M20 4 8.12 15.88")),
            new(Circle(6,18,3)),
            new(Path("M14.8 14.8 20 20"))]),
        "Paste" => new(24, 24, [
            new(Box(8,2,8,4,0.44)),
            new(Path("M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"))]),
        "Layers" => new(24, 24, [
            new(Path("M12.83 2.18C12.3 1.94 11.7 1.94 11.17 2.18L2.6 6.08C1.8 6.44 1.8 7.56 2.6 7.92L11.17 11.82C11.7 12.06 12.3 12.06 12.83 11.82L21.4 7.92C22.2 7.56 22.2 6.44 21.4 6.08L12.83 2.18Z")),
            new(Path("M22 12.65L12.83 16.81C12.3 17.05 11.7 17.05 11.17 16.81L2 12.65")),
            new(Path("M22 17.65L12.83 21.81C12.3 22.05 11.7 22.05 11.17 21.81L2 17.65"))]),
        "ChevronRight" => new(24, 24, [
            new(Path("M9 18L15 12L9 6"))]),
        "Grip" => new(24, 24, [
            new(Path("M4.5,8 H19.5 M4.5,12 H19.5 M4.5,16 H19.5"))]),
        "FitScreen" => new(24, 24, [
            new(Path("M9.5,9.5 L4,4 M4,4 H8.5 M4,4 V8.5")),
            new(Path("M14.5,9.5 L20,4 M20,4 H15.5 M20,4 V8.5")),
            new(Path("M14.5,14.5 L20,20 M20,20 H15.5 M20,20 V15.5")),
            new(Path("M9.5,14.5 L4,20 M4,20 H8.5 M4,20 V15.5"))]),
        "AddCapture" => new(24, 24, [
            new(Path("M3,8 V5 A2,2 0 0 1 5,3 H8 M16,3 H19 A2,2 0 0 1 21,5 V8 M21,16 V19 A2,2 0 0 1 19,21 H16 M8,21 H5 A2,2 0 0 1 3,19 V16")),
            new(Path("M12,8.5 V15.5 M8.5,12 H15.5"))]),
        "ExtractText" => new(24, 24, [
            new(Path("M3,8 V5 A2,2 0 0 1 5,3 H8 M16,3 H19 A2,2 0 0 1 21,5 V8 M21,16 V19 A2,2 0 0 1 19,21 H16 M8,21 H5 A2,2 0 0 1 3,19 V16")),
            new(Path("M7.5,9 H16.5 M7.5,12.5 H16.5 M7.5,16 H12.5"))]),
        "Gif" => new(24, 24, [
            new(Box(3,4.5,18,15,2)),
            new(Path("M10.5,8.75 L15.75,12 L10.5,15.25 Z"))]),
        "Check" => new(24, 24, [
            new(Path("M20 6L9 17L4 12"))]),
        "SelectAll" => new(24, 24, [
            new(Box(3.5,3.5,17,17,3)),
            new(Path("M8,12.3 L11,15.3 L16.5,9.3"))]),
        "CopyTo" => new(24, 24, [
            new(Path("M3,10.5 A1.5,1.5 0 0 1 4.5,9 H9.5 L11.5,11.5 H19.5 A1.5,1.5 0 0 1 21,13 V19 A1.5,1.5 0 0 1 19.5,20.5 H4.5 A1.5,1.5 0 0 1 3,19 Z")),
            new(Path("M15,2.5 V7.5 M12.8,5.3 L15,7.5 L17.2,5.3"))]),
        "Share" => new(24, 24, [
            new(Path("M5,11.5 V19 A1.5,1.5 0 0 0 6.5,20.5 H17.5 A1.5,1.5 0 0 0 19,19 V11.5")),
            new(Path("M12,15 V3.5")),
            new(Path("M7.5,8 L12,3.5 L16.5,8"))]),
        "SortDescending" => new(24, 24, [
            new(Path("M3.5,6.5 H13.5 M3.5,12 H10.5 M3.5,17.5 H7.5")),
            new(Path("M18,5 V19 M15,16 L18,19 L21,16"))]),
        "Refresh" => new(24, 24, [
            new(Path("M19.33,9.33 A7.8,7.8 0 1 1 14.67,4.67")),
            new(Path("M11.54,5.66 L14.67,4.67 L12.91,1.9"))]),
        "Play" => new(24, 24, [
            new(Path("M9.5,6.5 L17,12 L9.5,17.5 Z"))]),
        "Photo" => new(24, 24, [
            new(Box(3,3,18,18,2)),
            new(Circle(9,9,2)),
            new(Path("M21 15 17.5 11.5 6 21"))]),
        "Gear" => new(24, 24, [
            new(Circle(12,12,6.6)),
            new(Path("M18.6,12 H21 M16.67,16.67 L18.36,18.36 M12,18.6 V21 M7.33,16.67 L5.64,18.36 M5.4,12 H3 M7.33,7.33 L5.64,5.64 M12,5.4 V3 M16.67,7.33 L18.36,5.64")),
            new(Circle(12,12,2.6))]),
        "Keyboard" => new(24, 24, [
            new(Box(2.75,5.75,18.5,12.5,1.39)),
            new(Path("M6.5 9.5H7M10 9.5H10.5M13.5 9.5H14M17 9.5H17.5M6.5 12.25H7M10 12.25H10.5M13.5 12.25H14M17 12.25H17.5")),
            new(Path("M8.5 15H15.5"))]),
        "TaskView" => new(24, 24, [
            new(Box(3,4,10.5,16,2)),
            new(Box(16.5,4,4.5,6.5,1.5)),
            new(Box(16.5,13.5,4.5,6.5,1.5))]),
        "Video" => new(24, 24, [
            new(Box(3,7.5,13,9,2)),
            new(Path("M16,13.2 L20.5,15.8 V8.2 L16,10.8 Z"))]),
        "Camera" => new(24, 24, [
            new(Path("M3,9.5 A2,2 0 0 1 5,7.5 H8 L9.5,5 H14.5 L16,7.5 H19 A2,2 0 0 1 21,9.5 V18 A2,2 0 0 1 19,20 H5 A2,2 0 0 1 3,18 Z")),
            new(Circle(12,13.5,3.4))]),
        "Sliders" => new(24, 24, [
            new(Path("M3.5,7 H20.5 M3.5,12 H20.5 M3.5,17 H20.5")),
            new(Circle(9,7,1.9)),
            new(Circle(15.5,12,1.9)),
            new(Circle(8,17,1.9))]),
        "Info" => new(24, 24, [
            new(Circle(12,12,9)),
            new(Path("M12,7.4 H12.01")),
            new(Path("M12,11 V16.6"))]),
        "SortAscending" => new(24, 24, [
            new(Path("M3.5,17.5 H13.5 M3.5,12 H10.5 M3.5,6.5 H7.5")),
            new(Path("M18,19 V5 M15,8 L18,5 L21,8"))]),
        "Warning" => new(24, 24, [
            new(Path("M10.3,3.9 A2,2 0 0 1 13.7,3.9 L21.4,17.5 A2,2 0 0 1 19.7,20.5 H4.3 A2,2 0 0 1 2.6,17.5 Z")),
            new(Path("M12,9 V13.6")),
            new(Path("M12,17 H12.01"))]),
        "Lock" => new(24, 24, [
            new(Box(4,11,16,10,1.11)),
            new(Path("M8 11V7A4 4 0 0 1 16 7V11"))]),
        "ShapeCloud" => new(24, 24, [
            new(Path("M17.4776 10.0001C17.485 10 17.4925 10 17.5 10C19.9853 10 22 12.0147 22 14.5C22 16.9853 19.9853 19 17.5 19H7C4.23858 19 2 16.7614 2 14C2 11.4003 3.98398 9.26407 6.52042 9.0227M17.4776 10.0001C17.4924 9.83536 17.5 9.66856 17.5 9.5C17.5 6.46243 15.0376 4 12 4C9.12324 4 6.76233 6.20862 6.52042 9.0227M17.4776 10.0001C17.3753 11.1345 16.9286 12.1696 16.2428 13M6.52042 9.0227C6.67826 9.00768 6.83823 9 7 9C8.12582 9 9.16474 9.37209 10.0005 10"), 1.613, Transform: Small)]),
        "SelectBox" => new(24, 24, [
            new(Path("M14.5352 11.0865L18.5575 12.6605C20.8775 13.5683 22.0375 14.0222 21.9991 14.7422C21.9606 15.4622 20.75 15.7924 18.3288 16.4527C17.6079 16.6493 17.2475 16.7476 16.9976 16.9976C16.7476 17.2475 16.6493 17.6079 16.4527 18.3288C15.7924 20.75 15.4622 21.9606 14.7422 21.9991C14.0222 22.0375 13.5683 20.8775 12.6605 18.5575L11.0865 14.5352C10.136 12.1062 9.6608 10.8918 10.2763 10.2763C10.8918 9.6608 12.1062 10.136 14.5352 11.0865Z"), 1.613, Transform: Small),
            new(Path("M2 8.5V11.5M11.5 2H8.5M8.5 18H9M18 9V8.5M4.5 18C3.11929 18 2 16.8807 2 15.5M2 4.5C2 3.11929 3.11929 2 4.5 2M18 4.5C18 3.11929 16.8807 2 15.5 2"), 1.613, Transform: Small)]),
        "Lasso" => new(24, 24, [
            new(Path("M8.75 19.08C5.18 18.65 2.51 17.51 2.5 15.46c-.01-1.7 1.75-2.81 2.45-4.68.45-1.2.38-2.29.58-3.12C6.28 4.52 8.78 2.7 12.3 2.7c3.808 0 6.756 2.63 8.138 6.784"), Dashed: true),
            new(Path("M14.5352 11.0865L18.5575 12.6605C20.8775 13.5683 22.0375 14.0222 21.9991 14.7422C21.9606 15.4622 20.75 15.7924 18.3288 16.4527C17.6079 16.6493 17.2475 16.7476 16.9976 16.9976C16.7476 17.2475 16.6493 17.6079 16.4527 18.3288C15.7924 20.75 15.4622 21.9606 14.7422 21.9991C14.0222 22.0375 13.5683 20.8775 12.6605 18.5575L11.0865 14.5352C10.136 12.1062 9.6608 10.8918 10.2763 10.2763C10.8918 9.6608 12.1062 10.136 14.5352 11.0865Z"), 1.613, Transform: Small)]),
        "TextSelect" => new(24, 24, [
            new(Path("M9 6V18M9 6C9 4.89543 9.89543 4 11 4M9 6C9 4.89543 8.10457 4 7 4M9 18C9 19.1046 9.89543 20 11 20M9 18C9 19.1046 8.10457 20 7 20"), 1.667, Transform: Text),
            new(Path("M12 8H18C19.8856 8 20.8284 8 21.4142 8.58579C22 9.17157 22 10.1144 22 12C22 13.8856 22 14.8284 21.4142 15.4142C20.8284 16 19.8856 16 18 16H12M6 16C4.11438 16 3.17157 16 2.58579 15.4142C2 14.8284 2 13.8856 2 12C2 10.1144 2 9.17157 2.58579 8.58579C3.17157 8 4.11438 8 6 8"), 1.667, Transform: Text),
            new(Path("M17.8908 16.3389L19.7009 17.0472C20.7449 17.4557 21.2669 17.6600 21.2496 17.9840C21.2323 18.3080 20.6875 18.4566 19.5980 18.7537C19.2736 18.8422 19.1114 18.8864 18.9989 18.9989C18.8864 19.1114 18.8422 19.2736 18.7537 19.5980C18.4566 20.6875 18.3080 21.2323 17.9840 21.2496C17.6600 21.2669 17.4557 20.7449 17.0472 19.7009L16.3389 17.8908C15.9112 16.7978 15.6974 16.2513 15.9743 15.9743C16.2513 15.6974 16.7978 15.9112 17.8908 16.3389Z"))]),
        "Duplicate" => new(24, 24, [
            new(Path("M15 12V18")),
            new(Path("M12 15H18")),
            new(Path("M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2")),
            new(Box(8,8,14,14,1.56))]),
        _ => throw new ArgumentException($"Unknown Survey icon '{name}'.", nameof(name))
    };
}
