using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using WinShot.Core;

namespace WinShot.SettingsUi;

// Settings-only paths. Editor glyphs stay in their own catalog.
public sealed class CaptureSymbol : Control
{
    public string Symbol { get; set; } = "reticle";
    private Geometry? _geometry;
    protected override void OnRender(DrawingContext context)
    {
        var pen = new Pen(Foreground, 1.9)
        {
            StartLineCap = PenLineCap.Round, EndLineCap = PenLineCap.Round, LineJoin = PenLineJoin.Round
        };
        context.PushTransform(new ScaleTransform(ActualWidth / 24, ActualHeight / 24));
        context.DrawGeometry(null, pen, _geometry ??= CaptureIcons.Geometry(Symbol));
        context.Pop();
    }
}
