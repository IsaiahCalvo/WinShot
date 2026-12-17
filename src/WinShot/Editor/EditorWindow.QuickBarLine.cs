using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using WinShot.Core;

namespace WinShot.Editor;

public partial class EditorWindow
{
    private static readonly (LineBorderStyle Style, string Label, string Glyph)[] QuickBarLineChoices =
    {
        (LineBorderStyle.Solid, "Solid", "M1,6 H23"),
        (LineBorderStyle.Dashed, "Dashed", "M1,6 H6 M9.5,6 H14.5 M18,6 H23"),
        (LineBorderStyle.Dotted, "Dotted", "M1,6 H23"),
        (LineBorderStyle.Cloud, "Cloud", "M1,7.375 a2.75,2.75 0 0 1 5.5,0 2.75,2.75 0 0 1 5.5,0 2.75,2.75 0 0 1 5.5,0 2.75,2.75 0 0 1 5.5,0"),
    };
    private Border? _quickBarLineCard;
    private Panel? _quickBarWidths;
    private StackPanel? _quickBarStyles;
    private Border? _quickBarLineRule;
    private readonly Dictionary<int, Button> _quickBarWidthChips = new();
    private readonly Dictionary<LineBorderStyle, Button> _quickBarStyleRows = new();
    private Grid? _quickBarCustomColorFace;
    private QuickBarSide _quickBarSide;
    private Rect _quickBarBounds;

    private AnnotationData[] QuickBarMarks() => SelectionList().OfType<FrameworkElement>()
        .Select(fe => fe.Tag).OfType<AnnotationData>().ToArray();

    private void SyncQuickBarPaint(bool visible, string?[] types)
    {
        if (!visible) return;
        var marks = QuickBarMarks();
        bool dots = types.All(t => t is AnnotationData.TypeLine or AnnotationData.TypeArrow
            or AnnotationData.TypeCurvedArrow or AnnotationData.TypePolyline
            or AnnotationData.TypeFreehand or AnnotationData.TypeHighlighter);
        Color? Stroke(AnnotationData? mark) => mark?.Color is string hex && TryParseColor(hex, out var value)
            ? dots ? AnnotationStyle.Opaque(value) : value : null;
        Color? first = Stroke(marks.FirstOrDefault());
        Color? stroke = marks.Skip(1).Any(m => Stroke(m) != first) ? null : first;
        Color Fill(AnnotationData mark) => AnnotationStyle.FillColorFrom(mark, Stroke(mark) ?? Colors.Transparent);
        Color fill = !dots && marks.Length > 0 ? Fill(marks[0]) : Colors.Transparent;
        if (!dots && marks.Skip(1).Any(m => Fill(m) != fill)) fill = Colors.Transparent;
        if (_quickBarLastPaint == (stroke, fill, dots)) return;
        _quickBarLastPaint = (stroke, fill, dots);
        Color? opaque = stroke is Color paint ? AnnotationStyle.Opaque(paint) : null;
        foreach (var (button, face, color) in _quickBarColorDots)
        {
            button.Visibility = dots ? Visibility.Visible : Visibility.Collapsed;
            if (dots) PaintDot(face, color, opaque == color, custom: false);
        }
        if (dots)
        {
            _quickBarCustomColorFace ??= new Grid { Width = 22, Height = 22 };
            _quickBarPaintBtn!.Content = _quickBarCustomColorFace;
            PaintDot(_quickBarCustomColorFace, opaque ?? Colors.Transparent,
                opaque is Color value && !QuickBarColours.Contains(value), custom: true);
        }
        else
        {
            _quickBarPaintBtn!.Content = _quickBarPaintOuter!.Parent;
            _quickBarPaintOuter.Stroke = stroke is Color color ? new SolidColorBrush(color) : (Brush)FindResource("ChromeTextMutedBrush");
            _quickBarPaintInner!.Fill = new SolidColorBrush(fill);
        }
    }

    private Viewbox LineStyleSample(LineBorderStyle style, double size)
    {
        var choice = QuickBarLineChoices.FirstOrDefault(c => c.Style == style);
        var path = new Path
        {
            Data = Geometry.Parse(choice.Glyph ?? QuickBarLineChoices[0].Glyph),
            StrokeThickness = 1.5,
            StrokeLineJoin = PenLineJoin.Round,
            Stroke = (Brush)FindResource("ChromeTextMutedBrush"),
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
        };
        if (style == LineBorderStyle.Dotted)
        {
            path.StrokeDashArray = new DoubleCollection { 0.667, 2.667 };
            path.StrokeDashCap = PenLineCap.Round;
        }
        return new Viewbox { Width = size, Height = size / 2, Child = new Canvas { Width = 24, Height = 12, Children = { path } } };
    }

    private void BuildQuickBarLineCard()
    {
        var chromeText = (Brush)FindResource("ChromeTextMutedBrush");
        _quickBarWidths = new UniformGrid { Rows = 1 };
        foreach (int width in QuickBarWidths)
        {
            string label = width.ToString(CultureInfo.InvariantCulture);
            var content = new Grid { Height = 30 };
            content.Children.Add(new Rectangle
            {
                Width = 18, Height = Math.Min(6, width), RadiusX = 3, RadiusY = 3,
                VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 8, 0, 0), Fill = chromeText,
            });
            content.Children.Add(new TextBlock { Text = label, FontSize = 10, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Bottom });
            var chip = LineCardButton(content, $"Line width {label}", () => { ApplySize(width); SyncQuickBarLine(); }, 36);
            _quickBarWidths.Children.Add(chip);
            _quickBarWidthChips.Add(width, chip);
        }
        _quickBarLineRule = new Border { Height = 1, Margin = new Thickness(0, 6, 0, 6), Background = (Brush)FindResource("ChromeHairlineBrush") };
        _quickBarStyles = new StackPanel();
        foreach (var (style, label, _) in QuickBarLineChoices)
        {
            var row = new StackPanel { Width = 152, Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            row.Children.Add(LineStyleSample(style, 24));
            row.Children.Add(new TextBlock { Text = label, FontSize = 13, Margin = new Thickness(10, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            var button = LineCardButton(row, label, () => { ApplyQuickBarLineStyle(style); SyncQuickBarLine(); }, 30);
            button.HorizontalContentAlignment = HorizontalAlignment.Left;
            _quickBarStyles.Children.Add(button);
            _quickBarStyleRows.Add(style, button);
        }
        _quickBarLineCard = new Border
        {
            Width = 196, Padding = new Thickness(6), CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1), BorderBrush = (Brush)FindResource("ChromeHairlineBrush"),
            Background = (Brush)FindResource("ChromePopoverBrush"),
            Child = new ScrollViewer
            {
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Focusable = false,
                Content = new StackPanel { Children = { _quickBarWidths, _quickBarLineRule, _quickBarStyles } },
            },
            RenderTransform = new TranslateTransform(), Visibility = Visibility.Collapsed,
        };
        System.Windows.Automation.AutomationProperties.SetName(_quickBarLineCard, "Line width and style");
        OverlayCanvas.Children.Add(_quickBarLineCard);
    }

    private Button LineCardButton(UIElement face, string name, Action click, double height)
    {
        Button button = QuickBarButton(face, name, click);
        button.Width = double.NaN;
        button.Height = height;
        button.Focusable = true;
        button.Foreground = (Brush)FindResource("ChromeTextMutedBrush");
        return button;
    }

    private void SyncQuickBarLine()
    {
        if (_quickBarLineBtn?.Visibility != Visibility.Visible) { CloseQuickBarLineCard(); return; }
        var marks = QuickBarMarks();
        var style = marks.Select(AnnotationStyle.LineStyleFrom).Distinct().Take(2).ToArray();
        LineBorderStyle? current = style.Length == 1 ? style[0] : null;
        var glyph = current ?? LineBorderStyle.Solid;
        if (_quickBarIconStyle != glyph)
        {
            _quickBarLineBtn.Content = LineStyleSample(glyph, 20);
            _quickBarIconStyle = glyph;
        }
        if (_quickBarLineCard is not { Visibility: Visibility.Visible }) return;
        var types = SelectedTypes();
        if (SelectionQuickBarLayout.Plan(types) is not QuickBarPlan plan) return;
        var widths = marks.Select(m => m.Thickness).ToArray();
        _quickBarWidths!.Visibility = plan.Width ? Visibility.Visible : Visibility.Collapsed;
        _quickBarStyles!.Visibility = plan.Style ? Visibility.Visible : Visibility.Collapsed;
        _quickBarLineRule!.Visibility = plan.Width && plan.Style ? Visibility.Visible : Visibility.Collapsed;
        Brush chosen = (Brush)FindResource("ChromeControlBrush");
        foreach (var (width, button) in _quickBarWidthChips)
            button.Background = widths.Length > 0 && widths.All(w => w is double value && Math.Abs(value - width) < 0.05)
                ? chosen : Brushes.Transparent;
        foreach (var (value, button) in _quickBarStyleRows)
        {
            button.Visibility = value != LineBorderStyle.Cloud || SelectionQuickBarLayout.AllowsCloud(types)
                ? Visibility.Visible : Visibility.Collapsed;
            button.Background = value == current ? chosen : Brushes.Transparent;
        }
    }

    private void ToggleQuickBarLineCard()
    {
        if (CloseQuickBarLineCard()) return;
        if (_quickBar is not { IsVisible: true } || _quickBarLineBtn?.IsVisible != true
            || !double.IsFinite(Canvas.GetLeft(_quickBar)) || !double.IsFinite(Canvas.GetTop(_quickBar))) return;
        if (_quickBarLineCard is null) BuildQuickBarLineCard();
        var card = _quickBarLineCard!;
        card.Visibility = Visibility.Visible;
        SyncQuickBarLine();
        bool above = PositionQuickBarLineCard();
        if (Motion.AnimationsEnabled())
        {
            var duration = new Duration(TimeSpan.FromMilliseconds(100));
            card.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, duration) { FillBehavior = FillBehavior.Stop });
            var translate = (TranslateTransform)card.RenderTransform;
            translate.BeginAnimation(TranslateTransform.YProperty,
                new DoubleAnimation(above ? 8 : -8, 0, duration) { FillBehavior = FillBehavior.Stop });
        }
        FirstLineCardButton()?.Focus();
    }

    private Button? FirstLineCardButton() => LineCardButtons().FirstOrDefault(b => b.Background != Brushes.Transparent)
        ?? LineCardButtons().FirstOrDefault();

    private IEnumerable<Button> LineCardButtons() =>
        _quickBarWidthChips.Values.Concat(_quickBarStyleRows.Values).Where(b => b.IsVisible && b.IsEnabled);

    private bool PositionQuickBarLineCard()
    {
        if (_quickBar is null || _quickBarLineCard is not Border card) return false;
        var bar = new Rect(Canvas.GetLeft(_quickBar), Canvas.GetTop(_quickBar), _quickBar.DesiredSize.Width, _quickBar.DesiredSize.Height);
        card.MaxHeight = Math.Max(38, Math.Max(bar.Top - _quickBarBounds.Top, _quickBarBounds.Bottom - bar.Bottom) - 14);
        card.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        var (position, above) = SelectionQuickBarLayout.LineCardPosition(bar, card.DesiredSize, _quickBarBounds, _quickBarSide);
        Canvas.SetLeft(card, position.X);
        Canvas.SetTop(card, position.Y);
        return above;
    }

    private bool CloseQuickBarLineCard(bool restoreFocus = true)
    {
        if (_quickBarLineCard is not { Visibility: Visibility.Visible } card) return false;
        bool hadFocus = card.IsKeyboardFocusWithin;
        card.Visibility = Visibility.Collapsed;
        if (restoreFocus && hadFocus && _quickBarLineBtn?.IsVisible == true) _quickBarLineBtn.Focus();
        return true;
    }

    private bool RouteQuickBarKey(KeyEventArgs e)
    {
        if (_quickBarLineCard?.Visibility != Visibility.Visible)
            return _quickBarLineBtn?.IsKeyboardFocused == true && e.Key is Key.Enter or Key.Space;
        if (e.Key == Key.Escape)
        {
            CloseQuickBarLineCard();
            e.Handled = true;
            return true;
        }
        if (!_quickBarLineCard.IsKeyboardFocusWithin) return false;
        if (e.Key is not (Key.Up or Key.Down or Key.Left or Key.Right or Key.Tab)) return e.Key is Key.Enter or Key.Space;
        var buttons = LineCardButtons().ToArray();
        int current = Array.IndexOf(buttons, Keyboard.FocusedElement);
        bool backwards = e.Key is Key.Up or Key.Left || (e.Key == Key.Tab && Keyboard.Modifiers.HasFlag(ModifierKeys.Shift));
        if (buttons.Length > 0)
            buttons[(current + (backwards ? buttons.Length - 1 : 1)) % buttons.Length].Focus();
        e.Handled = true;
        return true;
    }
}
