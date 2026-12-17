using System.Windows;
using System.Windows.Media;
using System.Windows.Shapes;

namespace WinShot.Editor;

/// <summary>A rectangle or ellipse keeps its drag bounds while the cloud crowns extend past them.</summary>
internal sealed class BoxCloudShape : Shape
{
    internal BoxCloudShape()
    {
        StrokeStartLineCap = PenLineCap.Round;
        StrokeEndLineCap = PenLineCap.Round;
        StrokeLineJoin = PenLineJoin.Round;
    }

    internal Geometry Data { get; private set; } = Geometry.Empty;

    internal void Rebuild(string type, double intensity)
    {
        var bounds = new Rect(0, 0, Width, Height);
        bool filled = Fill is not null && Fill.Opacity > 0 && Fill is not SolidColorBrush { Color.A: 0 };
        Data = CloudPath.ForBox(type, bounds, intensity, includeFill: filled);
        InvalidateMeasure();
        InvalidateVisual();
    }

    protected override Geometry DefiningGeometry => Data;

    protected override Geometry? GetLayoutClip(Size layoutSlotSize) =>
        ClipToBounds ? base.GetLayoutClip(layoutSlotSize) : null;
}
