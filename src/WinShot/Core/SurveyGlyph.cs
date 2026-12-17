using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Documents;
using System.Windows.Media;

namespace WinShot.Core;

/// <summary>One visual per button. Inherited foreground follows the host's theme and state.</summary>
public sealed class SurveyGlyph : FrameworkElement
{
    public static readonly DependencyProperty ForegroundProperty = TextElement.ForegroundProperty.AddOwner(
        typeof(SurveyGlyph), new FrameworkPropertyMetadata(SystemColors.ControlTextBrush,
            FrameworkPropertyMetadataOptions.Inherits | FrameworkPropertyMetadataOptions.AffectsRender));

    public Brush Foreground
    {
        get => (Brush)GetValue(ForegroundProperty);
        set => SetValue(ForegroundProperty, value);
    }

    private SurveyIconCatalog.Icon? _drawing;
    private string _icon = string.Empty;
    public string Icon
    {
        get => _icon;
        set
        {
            if (_icon == value) return;
            _drawing = SurveyIconCatalog.Get(value);
            _icon = value;
            InvalidateVisual();
        }
    }

    // A theme change can release an entire palette. Never freeze an inherited mutable brush.
    private static readonly ConditionalWeakTable<Brush, PenSet> Pens = new();

    private sealed class PenSet
    {
        // All joins in the original artwork are round.
        private readonly Dictionary<(double Width, PenLineCap Cap, bool Dashed), Pen> _pens = new();

        public Pen Get(Brush brush, in SurveyIconCatalog.Part part)
        {
            var key = (part.Width, part.Cap, part.Dashed);
            lock (_pens)
            {
                if (_pens.TryGetValue(key, out var pen)) return pen;
                pen = new Pen(brush, part.Width)
                {
                    StartLineCap = part.Cap, EndLineCap = part.Cap, LineJoin = PenLineJoin.Round
                };
                if (part.Dashed)
                {
                    pen.DashStyle = new DashStyle([1.8, 1.26], 0);
                    pen.DashCap = PenLineCap.Flat;
                }
                if (brush.IsFrozen) pen.Freeze();
                _pens.Add(key, pen);
                return pen;
            }
        }
    }

    protected override void OnRender(DrawingContext dc)
    {
        if (_drawing is null || Foreground is not { } brush) return;
        var pens = Pens.GetOrCreateValue(brush);
        dc.PushTransform(_drawing.TransformFor(RenderSize));
        foreach (ref readonly var part in _drawing.Parts)
        {
            if (part.Transform != null) dc.PushTransform(part.Transform);
            if (part.Opacity != 1) dc.PushOpacity(part.Opacity);
            dc.DrawGeometry(part.Fill ? brush : null, part.Width == 0 ? null : pens.Get(brush, part), part.Geometry);
            if (part.Opacity != 1) dc.Pop();
            if (part.Transform != null) dc.Pop();
        }
        dc.Pop();
    }
}
