using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;

namespace WinShot.Core;

public sealed class ToolbarColorSwatch : Grid
{
    public const double Size = 22;

    public static readonly DependencyProperty SwatchColorProperty = DependencyProperty.Register(
        nameof(SwatchColor), typeof(Color), typeof(ToolbarColorSwatch),
        new PropertyMetadata(Colors.Transparent, Refresh));

    public static readonly DependencyProperty IsSelectedProperty = DependencyProperty.Register(
        nameof(IsSelected), typeof(bool), typeof(ToolbarColorSwatch),
        new PropertyMetadata(false, Refresh));

    public Color SwatchColor
    {
        get => (Color)GetValue(SwatchColorProperty);
        set => SetValue(SwatchColorProperty, value);
    }

    public bool IsSelected
    {
        get => (bool)GetValue(IsSelectedProperty);
        set => SetValue(IsSelectedProperty, value);
    }

    private static void Refresh(DependencyObject element, DependencyPropertyChangedEventArgs args)
    {
        var swatch = (ToolbarColorSwatch)element;
        Draw(swatch, swatch.SwatchColor, swatch.IsSelected, matchRingColor: true);
    }

    internal static void Draw(Grid face, Color color, bool selected, bool matchRingColor = false)
    {
        face.Children.Clear();
        double luminance = ThemePalette.ColorLuminance(color.R, color.G, color.B);
        bool dark = NeedsHairline(luminance);
        if (selected)
        {
            Color ring = !matchRingColor && dark ? Color.FromRgb(0xD7, 0xDC, 0xE5) : color;
            face.Children.Add(new Ellipse
            {
                Width = Size, Height = Size, Stroke = new SolidColorBrush(ring), StrokeThickness = 1.5,
            });
        }

        var disc = new Ellipse { Width = 16, Height = 16, Fill = new SolidColorBrush(color) };
        if (!selected && dark)
        {
            disc.Stroke = new SolidColorBrush(Color.FromArgb(0x40, 0xFF, 0xFF, 0xFF));
            disc.StrokeThickness = 1;
        }
        face.Children.Add(disc);

        if (selected)
        {
            face.Children.Add(new Path
            {
                Data = Geometry.Parse("M2.1,5.2 L4,7.1 L7.9,3.1"),
                Stroke = luminance > 0.45 ? new SolidColorBrush(Color.FromRgb(0x0B, 0x0D, 0x12)) : Brushes.White,
                StrokeThickness = 1.1,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                StrokeLineJoin = PenLineJoin.Round,
                Width = 10,
                Height = 10,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            });
        }
    }

    private static bool NeedsHairline(double luminance)
    {
        const double panel = 0.0107;
        return (Math.Max(luminance, panel) + 0.05) / (Math.Min(luminance, panel) + 0.05) < 1.6;
    }
}
