using System.Buffers;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using System.Windows.Threading;
using WinShot.Core;
using SD = System.Drawing;
using SDPixel = System.Drawing.Imaging.PixelFormat;

namespace WinShot.Editor;

public partial class EditorWindow
{
    private const double AnnotationMargin = 16;
    private Rect _canvasBounds;
    private DispatcherOperation? _canvasBoundsRefresh;
    internal enum CanvasFillMode { Auto, Transparent, White, Black, Custom }
    private CanvasFillMode _canvasFillMode;
    private Color? _autoCanvasFill;
    private Color _customCanvasFill = Color.FromRgb(0x60, 0x86, 0xBC);
    private Popup? _canvasFillPopup;

    internal static readonly Color LegacyDarkCanvasFill = Color.FromRgb(0x18, 0x1A, 0x20);

    internal static (CanvasFillMode Mode, Color CustomColor) ParseCanvasFill(
        string? modeName, string? customHex, Color fallbackCustom)
    {
        Color custom = fallbackCustom;
        if (!string.IsNullOrWhiteSpace(customHex) && TryParseRgbHex(customHex, out Color parsedCustom))
            custom = parsedCustom;

        if (string.IsNullOrWhiteSpace(modeName))
            return (CanvasFillMode.Auto, custom);

        string trimmed = modeName.Trim();
        if (trimmed.Equals("Dark", StringComparison.OrdinalIgnoreCase))
            return (CanvasFillMode.Custom, LegacyDarkCanvasFill);

        if (Enum.TryParse<CanvasFillMode>(trimmed, ignoreCase: true, out var mode))
            return (mode, custom);

        return (CanvasFillMode.Auto, custom);
    }

    private static bool TryParseRgbHex(string text, out Color color)
    {
        color = default;
        string value = text.Trim().TrimStart('#');
        if (value.Length != 6 || !value.All(Uri.IsHexDigit))
            return false;
        color = (Color)ColorConverter.ConvertFromString("#" + value);
        return true;
    }

    private Color CanvasFillColor(CanvasFillMode mode) => mode switch
    {
        CanvasFillMode.Transparent => Colors.Transparent,
        CanvasFillMode.White => Colors.White,
        CanvasFillMode.Black => Colors.Black,
        CanvasFillMode.Custom => _customCanvasFill,
        _ => _autoCanvasFill ??= DetectCanvasFill(_source),
    };

    private void ApplyCanvasFillState(CanvasFillMode mode, Color customColor)
    {
        _canvasFillMode = mode;
        _customCanvasFill = customColor;
        UpdateCanvasFill();
        RefreshHighlighters();
    }

    internal void SetCanvasFill(CanvasFillMode mode, Color? customColor = null, bool recordUndo = true)
    {
        CanvasFillMode prevMode = _canvasFillMode;
        Color prevCustom = _customCanvasFill;
        Color nextCustom = customColor ?? _customCanvasFill;
        if (prevMode == mode && prevCustom == nextCustom)
            return;

        ApplyCanvasFillState(mode, nextCustom);
        if (!recordUndo)
            return;

        Push(new EditorAction(
            undo: () => ApplyCanvasFillState(prevMode, prevCustom),
            redo: () => ApplyCanvasFillState(mode, nextCustom)),
            apply: false);
    }

    private struct EdgeBin
    {
        public int Count, Red, Green, Blue;

        public readonly Color Mean() => Color.FromRgb(
            (byte)((Red + Count / 2) / Count), (byte)((Green + Count / 2) / Count),
            (byte)((Blue + Count / 2) / Count));
    }

    internal static Color DetectCanvasFill(SD.Bitmap source)
    {
        // The asynchronous tile converter also borrows and locks this bitmap.
        lock (source) return SampleCanvasEdge(source);
    }

    private static unsafe Color SampleCanvasEdge(SD.Bitmap source)
    {
        const int ring = 4, binCount = 1 << 15;
        int width = source.Width, height = source.Height;
        // Bound work on scrolling captures. Sample whole four-pixel strips so
        // a thin window frame has the same weight at every sampling interval.
        int step = 1 + (width + height - 1) / 2048;
        var format = source.PixelFormat switch
        {
            SDPixel.Format24bppRgb or SDPixel.Format32bppRgb or SDPixel.Format32bppPArgb => source.PixelFormat,
            _ => SDPixel.Format32bppArgb,
        };
        int bytes = format == SDPixel.Format24bppRgb ? 3 : 4;
        bool alpha = format is SDPixel.Format32bppArgb or SDPixel.Format32bppPArgb;
        var bins = ArrayPool<EdgeBin>.Shared.Rent(binCount);
        try
        {
            Array.Clear(bins, 0, binCount);
            EdgeBin all = default;
            int winner = 0, transparent = 0;
            void Sample(byte* p)
            {
                if (alpha && p[3] < 128) { transparent++; return; }
                int r = p[2], g = p[1], b = p[0];
                if (format == SDPixel.Format32bppPArgb && p[3] < 255)
                {
                    int a = p[3];
                    r = Math.Min(255, (r * 255 + a / 2) / a);
                    g = Math.Min(255, (g * 255 + a / 2) / a);
                    b = Math.Min(255, (b * 255 + a / 2) / a);
                }
                int key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3);
                ref var bin = ref bins[key];
                bin.Red += r;
                bin.Green += g;
                bin.Blue += b;
                if (++bin.Count > bins[winner].Count) winner = key;
                all.Count++;
                all.Red += r;
                all.Green += g;
                all.Blue += b;
            }

            var data = source.LockBits(new SD.Rectangle(0, 0, width, height),
                SD.Imaging.ImageLockMode.ReadOnly, format);
            try
            {
                for (int y = 0; y < height;)
                {
                    byte* row = (byte*)data.Scan0 + (nint)y * data.Stride;
                    if (y < ring || y >= height - ring)
                    {
                        for (int x = 0; x < width; x += step) Sample(row + x * bytes);
                        y++;
                    }
                    else
                    {
                        for (int x = 0; x < Math.Min(ring, width); x++) Sample(row + x * bytes);
                        for (int x = Math.Max(ring, width - ring); x < width; x++) Sample(row + x * bytes);
                        y = Math.Min(y + step, height - ring);
                    }
                }
            }
            finally { source.UnlockBits(data); }
            if (transparent * 10 > (all.Count + transparent) * 3) return Colors.Transparent;
            return bins[winner].Count * 5 >= all.Count ? bins[winner].Mean() : all.Mean();
        }
        finally { ArrayPool<EdgeBin>.Shared.Return(bins); }
    }

    // Geometry is always relative to the screenshot's top-left, including negative
    // coordinates. Only the paper outline and the export viewbox follow these bounds.
    private Rect SourceBounds => new(0, 0, _sourceWidth, _sourceHeight);

    private void QueueCanvasBoundsRefresh()
    {
        if (_closed || _canvasBoundsRefresh is not null) return;
        _canvasBoundsRefresh = Dispatcher.BeginInvoke(DispatcherPriority.Render, new Action(() =>
        {
            _canvasBoundsRefresh = null;
            if (!_closed) RefreshCanvasBounds();
        }));
    }

    private void RefreshCanvasBounds()
    {
        AnnotationCanvas.UpdateLayout();
        Rect source = SourceBounds;
        Rect ink = Rect.Empty;
        foreach (UIElement mark in AnnotationCanvas.Children)
        {
            if (mark.Visibility != Visibility.Visible) continue;
            Rect bounds = GetCanvasBounds(mark);
            if (!bounds.IsEmpty) ink.Union(bounds);
        }
        if (_dragging && _tool == EditorTool.Text && DragRect.Visibility == Visibility.Visible)
            ink.Union(new Rect(Canvas.GetLeft(DragRect), Canvas.GetTop(DragRect), DragRect.Width, DragRect.Height));
        if (_polyDraft is { } draft)
        {
            var draftBounds = new Rect(draft.Preview, draft.Preview);
            foreach (Point point in draft.Points) draftBounds.Union(point);
            draftBounds.Inflate(_thickness / 2, _thickness / 2);
            ink.Union(draftBounds);
        }
        SetCanvasBounds(AnnotationCanvasBounds(source, ink));
    }

    internal static Rect AnnotationCanvasBounds(Rect source, Rect ink)
    {
        if (ink.IsEmpty || source.Contains(ink)) return source;
        double left = ink.Left < source.Left ? Math.Floor(ink.Left - AnnotationMargin) : source.Left;
        double top = ink.Top < source.Top ? Math.Floor(ink.Top - AnnotationMargin) : source.Top;
        double right = ink.Right > source.Right ? Math.Ceiling(ink.Right + AnnotationMargin) : source.Right;
        double bottom = ink.Bottom > source.Bottom ? Math.Ceiling(ink.Bottom + AnnotationMargin) : source.Bottom;
        return new Rect(new Point(left, top), new Point(right, bottom));
    }

    private void SetCanvasBounds(Rect bounds)
    {
        bool expanded = bounds != SourceBounds;
        if (_canvasBounds == bounds && CanvasSizeReadout.Text.Length != 0 &&
            expanded == (CanvasPadding.Visibility == Visibility.Visible)) return;
        _canvasBounds = bounds;
        CanvasSizeReadout.Text = $"{bounds.Width:0} × {bounds.Height:0} px";
        CanvasPadding.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;
        if (CanvasFillChip.Visibility != CanvasPadding.Visibility)
        {
            CanvasFillChip.Visibility = CanvasPadding.Visibility;
            if (expanded)
            {
                UpdateCanvasFill();
                if (Motion.AnimationsEnabled())
                    CanvasFillChip.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1,
                        TimeSpan.FromMilliseconds(120)) { FillBehavior = FillBehavior.Stop });
            }
            else if (_canvasFillPopup != null) _canvasFillPopup.IsOpen = false;
        }
        if (expanded)
        {
            Canvas.SetLeft(CanvasPadding, bounds.X);
            Canvas.SetTop(CanvasPadding, bounds.Y);
            CanvasPadding.Width = bounds.Width;
            CanvasPadding.Height = bounds.Height;
            var inner = new Rect(-bounds.X, -bounds.Y, _sourceWidth, _sourceHeight);
            CanvasPadding.Clip = new CombinedGeometry(GeometryCombineMode.Exclude,
                new RectangleGeometry(new Rect(bounds.Size)), new RectangleGeometry(inner));
        }
        SyncCaptureShadow();
    }

    private static Brush CanvasFillBrush(Color color)
    {
        if (color.A != 0) return new SolidColorBrush(color);
        var pattern = new DrawingGroup();
        using (var dc = pattern.Open())
        {
            dc.DrawRectangle(Brushes.White, null, new Rect(0, 0, 8, 8));
            dc.DrawRectangle(Brushes.LightGray, null, new Rect(0, 0, 4, 4));
            dc.DrawRectangle(Brushes.LightGray, null, new Rect(4, 4, 4, 4));
        }
        var checker = new DrawingBrush(pattern)
        {
            TileMode = TileMode.Tile, ViewportUnits = BrushMappingMode.Absolute,
            Viewport = new Rect(0, 0, 8, 8),
        };
        checker.Freeze();
        return checker;
    }

    private void UpdateCanvasFill()
    {
        CanvasPadding.Background = CanvasFillSwatch.Fill = CanvasFillBrush(CanvasFillColor(_canvasFillMode));
        CanvasPadding.UseLayoutRounding = false;
        RenderOptions.SetEdgeMode(CanvasPadding, EdgeMode.Aliased);
        CanvasFillLabel.Text = $"Canvas: {_canvasFillMode}";
    }

    private void OnCanvasFillClick(object sender, RoutedEventArgs e)
    {
        var rows = new StackPanel();
        var popup = new Popup
        {
            PlacementTarget = CanvasFillChip, Placement = PlacementMode.Top,
            AllowsTransparency = true, StaysOpen = false,
            Child = new Border
            {
                Style = (Style)FindResource("PopoverCard"), Margin = new Thickness(8, 8, 8, 6),
                Padding = new Thickness(5), Child = rows,
            },
        };
        _canvasFillPopup = popup;
        popup.Closed += (_, _) => { if (_canvasFillPopup == popup) _canvasFillPopup = null; };
        rows.PreviewKeyDown += (_, args) =>
        {
            if (args.Key != Key.Escape) return;
            args.Handled = true;
            popup.IsOpen = false;
            CanvasFillChip.Focus();
        };

        var hex = new TextBox
        {
            Style = (Style)FindResource("DarkTextBox"), Width = 82, Height = 26,
            Padding = new Thickness(5, 0, 5, 0), MaxLength = 7, Text = AnnotationStyle.ToRgbHex(_customCanvasFill),
            ToolTip = "Hex color (#RRGGBB)",
        };
        System.Windows.Automation.AutomationProperties.SetName(hex, "Custom canvas hex color");
        void Choose(CanvasFillMode mode)
        {
            Color nextCustom = _customCanvasFill;
            if (mode == CanvasFillMode.Custom)
            {
                if (!TryParseRgbHex(hex.Text, out nextCustom))
                {
                    hex.Focus();
                    hex.SelectAll();
                    return;
                }
            }
            popup.IsOpen = false;
            SetCanvasFill(mode, nextCustom, recordUndo: true);
            CanvasFillChip.Focus();
        }
        hex.KeyDown += (_, args) =>
        {
            if (args.Key != Key.Enter) return;
            args.Handled = true;
            Choose(CanvasFillMode.Custom);
        };
        Button? selected = null;
        foreach (CanvasFillMode mode in Enum.GetValues<CanvasFillMode>())
        {
            var content = new StackPanel { Orientation = Orientation.Horizontal };
            content.Children.Add(new Ellipse
            {
                Width = 14, Height = 14, Stroke = (Brush)FindResource("BorderStrongBrush"),
                Fill = CanvasFillBrush(CanvasFillColor(mode)), Margin = new Thickness(0, 0, 8, 0),
            });
            string title = mode == CanvasFillMode.Auto ? "Auto (Match edge)" : mode.ToString();
            content.Children.Add(new TextBlock { Text = title, VerticalAlignment = VerticalAlignment.Center });
            var button = new Button { Style = (Style)FindResource("ChromeMenuItem"), Content = content };
            System.Windows.Automation.AutomationProperties.SetName(button, title);
            if (mode == _canvasFillMode)
            {
                selected = button;
                button.Background = (Brush)FindResource("AccentWashBrush");
            }
            button.Click += (_, _) => Choose(mode);
            if (mode == CanvasFillMode.Custom)
            {
                var row = new DockPanel();
                DockPanel.SetDock(hex, Dock.Right);
                row.Children.Add(hex);
                row.Children.Add(button);
                rows.Children.Add(row);
            }
            else rows.Children.Add(button);
        }
        popup.IsOpen = true;
        selected?.Focus();
    }
}
