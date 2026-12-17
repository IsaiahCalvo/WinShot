using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace WinShot.Editor;

/// <summary>
/// Survey's selection quick bar (SelectionQuickBar.jsx) on WinShot's own chrome: pick a mark and
/// a small calm bar appears just above it with Colour, Width, Line style, Duplicate, Delete and
/// More. Every control is a shortcut onto what already exists — the toolbar's own colour, width
/// and line-style writes, the Ctrl+D duplicate, the Delete key and the right-click menu — so a
/// change made here is the same restyle and the same Undo step as the same change made in the
/// toolbar. The layout rules are in <see cref="SelectionQuickBarLayout"/>.
/// </summary>
public partial class EditorWindow
{
    // Survey's quick colour discs (quickStylePresets.js QUICK_COLOURS): red, blue, black.
    private static readonly Color[] QuickBarColours =
    {
        Color.FromRgb(0xFF, 0x00, 0x00),
        Color.FromRgb(0x00, 0x00, 0xFF),
        Color.FromRgb(0x00, 0x00, 0x00),
    };

    // Survey QUICK_BAR_WIDTHS.
    internal static readonly int[] QuickBarWidths = { 1, 2, 3, 4, 6, 8 };

    private Border? _quickBar;
    private StackPanel? _quickBarColourGroup;
    private Button? _quickBarPaintBtn;
    private readonly List<(Button Button, Grid Face, Color Color)> _quickBarColorDots = new();
    private Ellipse? _quickBarPaintOuter;
    private Ellipse? _quickBarPaintInner;
    private Button? _quickBarLineBtn;
    private LineBorderStyle? _quickBarIconStyle;
    private (Color? Stroke, Color Fill, bool Dots)? _quickBarLastPaint;
    private Button? _quickBarDuplicateBtn;
    private Button? _quickBarDeleteBtn;
    private Button? _quickBarMoreBtn;
    private Rectangle? _quickBarDividerA;
    private Rectangle? _quickBarDividerB;
    private bool _quickBarQueued;
    private IInputElement? _colorPickerHomeTarget;

    private void WireSelectionQuickBar()
    {
        _quickBar = BuildQuickBar();
        OverlayCanvas.Children.Add(_quickBar);
        PreviewMouseDown += (_, e) =>
        {
            if (_quickBarLineCard?.Visibility == Visibility.Visible && !IsQuickBarSource(e.OriginalSource))
                CloseQuickBarLineCard(restoreFocus: false);
        };
        // Zoom and scroll move the selection on screen without changing it.
        ViewTranslate.Changed += (_, _) => QueueQuickBarUpdate();
        ViewScale.Changed += (_, _) => QueueQuickBarUpdate();
        Viewport.SizeChanged += (_, _) => QueueQuickBarUpdate();
        // The bar hides at once while a selection is moved, resized or rotated, and comes back
        // as soon as the gesture ends (Drawboard's timing: no fade).
        Viewport.PreviewMouseUp += (_, _) => QueueQuickBarUpdate();
        ColorPickerPopup.Closed += (_, _) =>
        {
            if (_colorPickerHomeTarget is UIElement home)
            {
                ColorPickerPopup.PlacementTarget = home;
                _colorPickerHomeTarget = null;
            }
        };
    }

    private bool IsQuickBarSource(object? source) => source is DependencyObject d
        && (Inside(_quickBar, d) || Inside(_quickBarLineCard, d));

    private static bool Inside(Visual? root, DependencyObject node) =>
        root is not null && node is Visual visual && (ReferenceEquals(root, visual) || root.IsAncestorOf(visual));

    private Border BuildQuickBar()
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        _quickBarColourGroup = new StackPanel
        {
            Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(3, 0, 3, 0),
        };
        foreach (Color c in QuickBarColours)
        {
            Color colour = c;
            var disc = new Grid { Width = 22, Height = 22 };
            string name = AnnotationStyle.ToRgbHex(colour) switch
            {
                "#FF0000" => "Red",
                "#0000FF" => "Blue",
                _ => "Black",
            };
            var btn = QuickBarButton(disc, name, () =>
            {
                CloseQuickBarLineCard();
                StrokeWellBtn.IsChecked = true;
                _color = colour;
                RestyleSelected(color: colour, thickness: null, fill: null);
                SyncColorWellIndicator();
            });
            btn.Width = btn.Height = 22;
            btn.Margin = new Thickness(2, 0, 2, 0);
            _quickBarColorDots.Add((btn, disc, c));
            _quickBarColourGroup.Children.Add(btn);
        }
        var paint = new Grid { Width = 22, Height = 22 };
        _quickBarPaintOuter = new Ellipse { Width = 18, Height = 18, StrokeThickness = 3 };
        _quickBarPaintInner = new Ellipse { Width = 9, Height = 9 };
        paint.Children.Add(_quickBarPaintOuter);
        paint.Children.Add(_quickBarPaintInner);
        _quickBarPaintBtn = QuickBarButton(paint, "Color", OpenQuickBarColourPicker);
        _quickBarPaintBtn.Width = _quickBarPaintBtn.Height = 22;
        _quickBarPaintBtn.Margin = new Thickness(2, 0, 2, 0);
        _quickBarColourGroup.Children.Add(_quickBarPaintBtn);
        row.Children.Add(_quickBarColourGroup);

        _quickBarDividerA = Divider();
        row.Children.Add(_quickBarDividerA);

        _quickBarLineBtn = QuickBarButton(LineStyleSample(LineBorderStyle.Solid, 20), "Line", ToggleQuickBarLineCard);
        _quickBarLineBtn.Focusable = true;
        row.Children.Add(_quickBarLineBtn);

        _quickBarDividerB = Divider();
        row.Children.Add(_quickBarDividerB);

        _quickBarDuplicateBtn = QuickBarButton(Icon("SurveyIcon.Duplicate"), "Duplicate (Ctrl+D)", DuplicateSelectedAnnotations);
        _quickBarDeleteBtn = QuickBarButton(Icon("SurveyIcon.Trash"), "Delete (Del)", DeleteSelected);
        _quickBarMoreBtn = QuickBarButton(Icon("SurveyIcon.More"), "More", OpenQuickBarMoreMenu);
        row.Children.Add(_quickBarDuplicateBtn);
        row.Children.Add(_quickBarDeleteBtn);
        row.Children.Add(Divider());
        row.Children.Add(_quickBarMoreBtn);

        var bar = new Border
        {
            Height = 36,
            Padding = new Thickness(2, 0, 2, 0),
            CornerRadius = new CornerRadius(8),
            BorderThickness = new Thickness(1),
            Background = (Brush)FindResource("ChromePopoverBrush"),
            BorderBrush = (Brush)FindResource("ChromeHairlineBrush"),
            Visibility = Visibility.Collapsed,
            Child = row,
            Effect = new DropShadowEffect { BlurRadius = 12, ShadowDepth = 4, Direction = 270, Opacity = 0.3 },
        };
        System.Windows.Automation.AutomationProperties.SetName(bar, "Selection actions");
        // A click on the bar must never reach the canvas underneath, where it would deselect.
        bar.PreviewMouseRightButtonUp += (_, e) => e.Handled = true;
        bar.MouseDown += (_, e) => e.Handled = true;
        return bar;

        Rectangle Divider() => new() { Style = (Style)FindResource("ToolbarDivider"), Height = 18, Margin = new Thickness(3, 0, 3, 0) };
        UIElement Icon(string key) => new ContentControl { Content = FindResource(key), IsHitTestVisible = false };
    }

    private Button QuickBarButton(UIElement content, string name, Action act)
    {
        var btn = new Button
        {
            Style = (Style)FindResource("CompactToolIconButton"),
            Width = 32,
            Height = 32,
            Content = content,
            ToolTip = name,
            Focusable = false,
        };
        System.Windows.Automation.AutomationProperties.SetName(btn, name);
        btn.Click += (_, e) =>
        {
            e.Handled = true;
            act();
        };
        return btn;
    }

    /// <summary>Re-places the bar after the current input settles (several events can land at once).</summary>
    private void QueueQuickBarUpdate()
    {
        if (_quickBarQueued || _closed || _quickBar is null) return;
        _quickBarQueued = true;
        PostEditorUpdate(() =>
        {
            _quickBarQueued = false;
            UpdateQuickBar();
        }, DispatcherPriority.Background);
    }

    private string?[] SelectedTypes() =>
        SelectionList()
            .Where(el => AnnotationCanvas.Children.Contains(el))
            .Select(el => (el as FrameworkElement)?.Tag is AnnotationData m ? m.Type : null)
            .ToArray();

    /// <summary>Whether a pointer gesture is moving, resizing or turning the selection right now.</summary>
    private bool SelectionGestureActive() =>
        _movingSelection || _activeHandle >= 0 || _dragging || _marqueeSelecting || _panning
        || _brushAdjust is not null
        || (Viewport.IsMouseCaptured && Mouse.LeftButton == MouseButtonState.Pressed);

    private void UpdateQuickBar()
    {
        if (_quickBar is null || _closed) return;
        string?[] types = Array.Empty<string?>();
        QuickBarPlan? plan = _tool == EditorTool.Select && _activeText is null && !_sourceOperationActive
                             && !_adjustingCrop && !SelectionGestureActive()
                             && _annotationMenu?.IsOpen != true
            ? SelectionQuickBarLayout.Plan(types = SelectedTypes(), SelectionLocked())
            : null;
        if (plan is not QuickBarPlan p)
        {
            HideQuickBar();
            return;
        }

        _quickBarColourGroup!.Visibility = p.Colour ? Visibility.Visible : Visibility.Collapsed;
        _quickBarLineBtn!.Visibility = p.Width || p.Style ? Visibility.Visible : Visibility.Collapsed;
        _quickBarDividerA!.Visibility = p.Colour && (p.Width || p.Style) ? Visibility.Visible : Visibility.Collapsed;
        _quickBarDividerB!.Visibility = p.Colour || p.Width || p.Style ? Visibility.Visible : Visibility.Collapsed;
        _quickBarDeleteBtn!.Visibility = p.Delete ? Visibility.Visible : Visibility.Collapsed;
        SyncQuickBarPaint(p.Colour, types);
        SyncQuickBarLine();

        Rect? frame = QuickBarSelectionFrame();
        if (frame is not Rect sel)
        {
            HideQuickBar();
            return;
        }
        var (keepOut, preferBelow) = QuickBarKeepOut(sel);

        _quickBar.Visibility = Visibility.Visible;
        _quickBar.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
        Size size = _quickBar.DesiredSize;
        var bounds = new Rect(Viewport.RenderSize);
        var pos = SelectionQuickBarLayout.Position(sel, keepOut, preferBelow, bounds, size.Width, size.Height);
        if (pos is not var (left, top, side))
        {
            HideQuickBar();
            return;
        }
        Canvas.SetLeft(_quickBar, left);
        Canvas.SetTop(_quickBar, top);
        _quickBarSide = side;
        _quickBarBounds = bounds;
        if (_quickBarLineCard?.Visibility == Visibility.Visible) PositionQuickBarLineCard();
    }

    private void HideQuickBar()
    {
        if (_quickBar is not null)
            _quickBar.Visibility = _annotationMenu?.IsOpen == true ? Visibility.Hidden : Visibility.Collapsed;
        CloseQuickBarLineCard(restoreFocus: false);
    }

    /// <summary>The selection's on-screen box, handles included, in viewport pixels.</summary>
    private Rect? QuickBarSelectionFrame()
    {
        Rect union = Rect.Empty;
        foreach (UIElement el in SelectionList())
        {
            if (!AnnotationCanvas.Children.Contains(el)) continue;
            Rect b = GetCanvasBounds(el);
            if (b.IsEmpty) continue;
            union.Union(b);
        }
        if (union.IsEmpty) return null;
        Rect screen = AnnotationCanvas.TransformToVisual(OverlayCanvas).TransformBounds(union);
        // Room for the resize handles that sit on the frame.
        screen.Inflate(HandleScreenPx, HandleScreenPx);
        return screen;
    }

    /// <summary>
    /// The rotate grip and the spot its degree box opens in (selectionKeepOut): the bar never
    /// covers them, and takes the side away from the grip.
    /// </summary>
    private (IReadOnlyList<Rect> KeepOut, bool PreferBelow) QuickBarKeepOut(Rect selection)
    {
        if (_rotateThumb is not { Visibility: Visibility.Visible } thumb || !thumb.IsVisible)
            return (Array.Empty<Rect>(), false);
        Rect grip;
        try
        {
            grip = thumb.TransformToVisual(OverlayCanvas).TransformBounds(new Rect(thumb.RenderSize));
        }
        catch (InvalidOperationException)
        {
            return (Array.Empty<Rect>(), false);
        }
        var centre = new Point(selection.X + selection.Width / 2, selection.Y + selection.Height / 2);
        var gripCentre = new Point(grip.X + grip.Width / 2, grip.Y + grip.Height / 2);
        bool up = gripCentre.Y < centre.Y - 0.5;
        // Survey also keeps the degree box's spot clear even while the box is hidden, which
        // parked the bar a whole pill's height past the grip (Isaiah: "really far away from
        // the rotation handle"). The degree box only shows while the grip is hovered or
        // turned, so the bar keeps clear of the grip, and of the box only when it is up.
        if (RotationPill is { IsVisible: true } box)
        {
            try
            {
                Rect pill = box.TransformToVisual(OverlayCanvas).TransformBounds(new Rect(box.RenderSize));
                return (new[] { grip, pill }, up);
            }
            catch (InvalidOperationException) { }
        }
        return (new[] { grip }, up);
    }

    private void OpenQuickBarColourPicker()
    {
        CloseQuickBarLineCard();
        if (_quickBarPaintBtn is null) return;
        _colorPickerHomeTarget ??= ColorPickerPopup.PlacementTarget;
        ColorPickerPopup.PlacementTarget = _quickBarPaintBtn;
        StrokeWellBtn.IsChecked = true;
        BuildColorPickerPalette();
        SyncColorPickerInputs(CurrentStrokeBrush());
        PickerGridModeBtn.IsChecked = true;
        ColorPickerPopup.IsOpen = true;
    }

    /// <summary>The same write the toolbar's LINE STYLE dropdown makes, with the dropdown kept in step.</summary>
    private void ApplyQuickBarLineStyle(LineBorderStyle style)
    {
        _lineStyle = style;
        string tag = style.ToString().ToLowerInvariant();
        _syncingContext = true;
        try
        {
            foreach (object o in LineStyleBox.Items)
                if (o is ComboBoxItem item && string.Equals(item.Tag as string, tag, StringComparison.Ordinal))
                    LineStyleBox.SelectedItem = item;
        }
        finally
        {
            _syncingContext = false;
        }
        RestyleSelectedLineStyle(style);
        UpdateContextPanels();
        QueueQuickBarUpdate();
    }

    private void OpenQuickBarMoreMenu()
    {
        if (_quickBarMoreBtn is null) return;
        ContextMenu menu = GetAnnotationMenu();
        OpenQuickBarMenu(menu, _quickBarMoreBtn);
        HideQuickBar();
    }

    private static void OpenQuickBarMenu(ContextMenu menu, UIElement anchor)
    {
        menu.PlacementTarget = anchor;
        menu.Placement = PlacementMode.Bottom;
        menu.VerticalOffset = 4;
        menu.IsOpen = true;
    }
}
