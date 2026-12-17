using SD = System.Drawing;

namespace WinShot.Capture;

internal static class ScreenColorZoom
{
    private const int Cells = FastSelectorLoupeRenderer.Cells;

    internal readonly record struct Layout(SD.Rectangle Bounds, int Cell)
    {
        internal SD.Rectangle Target => new(Bounds.Left + Cells / 2 * Cell, Bounds.Top + Cells / 2 * Cell, Cell, Cell);
    }

    internal static Layout Arrange(SD.Point pointer, double scale)
    {
        int cell = FastSelectorLoupeRenderer.CellSize(scale);
        int edge = Cells * cell;
        return new Layout(new SD.Rectangle(pointer.X - edge / 2, pointer.Y - edge / 2, edge, edge), cell);
    }

    internal static void Draw(SD.Graphics graphics, Layout layout, SD.Bitmap snapshot, SD.Point pixel,
        SD.Rectangle monitorInSnapshot, double scale)
    {
        var lens = layout.Bounds;
        // Crop at the screen edge without letting the frame or the target follow the crop.
        var wanted = new SD.Rectangle(pixel.X - Cells / 2, pixel.Y - Cells / 2, Cells, Cells);
        var source = SD.Rectangle.Intersect(wanted, monitorInSnapshot);
        source.Intersect(new SD.Rectangle(SD.Point.Empty, snapshot.Size));
        var dest = new SD.Rectangle(
            lens.X + (source.X - wanted.X) * layout.Cell, lens.Y + (source.Y - wanted.Y) * layout.Cell,
            source.Width * layout.Cell, source.Height * layout.Cell);
        var loupe = new FastSelectorLoupe(true, wanted, lens,
            new SD.Point(lens.Left + lens.Width / 2, lens.Top + lens.Height / 2), "",
            layout.Cell, new SD.Point(Cells / 2, Cells / 2), FastSelectorLoupeLayout.CornerRadiusFor(lens.Width));
        FastSelectorLoupeRenderer.DrawLens(graphics, snapshot, source, dest, loupe, scale);
    }
}
