using SD = System.Drawing;

namespace WinShot.Capture;

public readonly record struct FastSelectorLoupe(
    bool IsVisible,
    SD.Rectangle SourceScreen,
    SD.Rectangle Bounds,
    SD.Point CrosshairCenter,
    string Coordinates,
    int Zoom,
    SD.Point TargetSample,
    int CornerRadius);

public static class FastSelectorLoupeLayout
{
    /// <summary>Pointer-follow offsets and the flip clearance, in LOGICAL px — every one of
    /// them is multiplied by the monitor scale before use. They were consumed raw, which put
    /// the loupe 16 logical px right of the pointer on a 150 % display instead of 24.</summary>
    private const int OffsetX = 24;
    private const int OffsetY = 52;
    internal const int FlipY = 56;

    /// <summary>Room the label pill needs below the loupe before the box has to flip above the
    /// pointer, in LOGICAL px.</summary>
    private const int LabelClearance = 58;

    public static FastSelectorLoupe Calculate(
        SD.Size clientSize,
        SD.Rectangle virtualScreen,
        SD.Point cursorClient,
        SD.Point cursorScreen,
        int loupeSize,
        int zoom,
        SD.Size dragSize = default,
        double scale = 1d)
    {
        if (clientSize.Width < 1 ||
            clientSize.Height < 1 ||
            virtualScreen.Width < 1 ||
            virtualScreen.Height < 1 ||
            cursorClient.X < 0 ||
            cursorClient.Y < 0 ||
            cursorClient.X >= clientSize.Width ||
            cursorClient.Y >= clientSize.Height ||
            loupeSize < 1 ||
            zoom < 1)
        {
            return default;
        }

        int sampleSize = Math.Max(1, (int)Math.Ceiling(loupeSize / (double)zoom));
        int sourceLeft = Clamp(cursorScreen.X - sampleSize / 2, virtualScreen.Left, virtualScreen.Right - sampleSize);
        int sourceTop = Clamp(cursorScreen.Y - sampleSize / 2, virtualScreen.Top, virtualScreen.Bottom - sampleSize);
        var source = new SD.Rectangle(sourceLeft, sourceTop, sampleSize, sampleSize);

        int offsetX = Px(OffsetX, scale);
        int offsetY = Px(OffsetY, scale);
        int left = cursorClient.X + offsetX;
        int top = cursorClient.Y + offsetY;
        if (left + loupeSize > clientSize.Width)
            left = cursorClient.X - offsetX - loupeSize;
        if (top + loupeSize + Px(LabelClearance, scale) > clientSize.Height)
            top = cursorClient.Y - Px(FlipY, scale) - loupeSize;

        left = Clamp(left, 0, Math.Max(0, clientSize.Width - loupeSize));
        top = Clamp(top, 0, Math.Max(0, clientSize.Height - loupeSize));
        var bounds = new SD.Rectangle(left, top, loupeSize, loupeSize);

        int crosshairX = bounds.Left + (int)Math.Round((cursorScreen.X - source.Left + 0.5) * zoom);
        int crosshairY = bounds.Top + (int)Math.Round((cursorScreen.Y - source.Top + 0.5) * zoom);
        var crosshair = new SD.Point(
            Clamp(crosshairX, bounds.Left, bounds.Right - 1),
            Clamp(crosshairY, bounds.Top, bounds.Bottom - 1));

        // Offset of the hovered pixel inside the captured sample bitmap. Used to
        // read its hex color and to highlight the exact target cell in the zoom.
        var targetSample = new SD.Point(
            Clamp(cursorScreen.X - source.Left, 0, sampleSize - 1),
            Clamp(cursorScreen.Y - source.Top, 0, sampleSize - 1));

        // CleanShot's loupe is a rounded SQUARE with a small corner radius (~8-10px
        // on a ~120px loupe). Scale the radius with the loupe so it stays subtle.
        int cornerRadius = CornerRadiusFor(loupeSize);

        return new FastSelectorLoupe(
            true,
            source,
            bounds,
            crosshair,
            SelectorReadout.Text(cursorScreen, dragSize),
            zoom,
            targetSample,
            cornerRadius);
    }

    internal static int CornerRadiusFor(int size) => Math.Clamp((int)Math.Round(size * 0.075), 6, 14);

    private static int Px(int logical, double scale) =>
        Math.Max(1, (int)Math.Round(logical * (scale is > 0d and < 100d ? scale : 1d)));

    private static int Clamp(int value, int min, int max)
    {
        if (max < min)
            return min;
        return Math.Min(Math.Max(value, min), max);
    }
}
