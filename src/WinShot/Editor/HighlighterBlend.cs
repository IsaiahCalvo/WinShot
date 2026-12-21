using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using WinShot.Core;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using SD = System.Drawing;
using SDPixel = System.Drawing.Imaging.PixelFormat;

namespace WinShot.Editor;

/// <summary>
/// Survey highlighter uses SVG <c>mix-blend-mode: multiply</c> against the page.
/// WPF cannot multiply a Path against the screenshot behind it, so live ink stays
/// an alpha fill and flatten (copy / save / pin / drag) composites each highlighter
/// with the CSS multiply-then-src-over formula, in z-order.
/// </summary>
internal static class HighlighterBlend
{
    /// <summary>
    /// CSS mix-blend-mode:multiply against an opaque backdrop, then src-over with
    /// source alpha: <c>Co = Cb * (1 - αs + αs * Cs)</c>.
    /// </summary>
    public static void MultiplyOnto(SD.Bitmap dest, SD.Bitmap overlay)
    {
        Composite(dest, overlay, multiply: true);
    }

    public static void SrcOver(SD.Bitmap dest, SD.Bitmap overlay)
    {
        Composite(dest, overlay, multiply: false);
    }

    /// <summary>
    /// Flatten CanvasHost: screenshot first, then each annotation in z-order.
    /// Highlighters multiply; everything else src-overs. When there are no
    /// highlighters this is the same as a single <see cref="BitmapEffects.RenderVisual"/>.
    /// </summary>
    public static SD.Bitmap Flatten(
        FrameworkElement canvasHost, UIElement screenshot, Canvas annotations, int pixelWidth, int pixelHeight) =>
        Flatten(canvasHost, screenshot, annotations, new Rect(0, 0, pixelWidth, pixelHeight));

    internal static SD.Bitmap Flatten(
        FrameworkElement canvasHost, UIElement screenshot, Canvas annotations, Rect region,
        Rect? source = null, IReadOnlyList<BitmapSource>? sourceTiles = null)
    {
        var children = annotations.Children.Cast<UIElement>().OrderBy(Panel.GetZIndex).ToList();
        bool anyHighlighter = children.Any(IsHighlighter);
        if (!anyHighlighter && sourceTiles is null)
            return BitmapEffects.RenderVisual(canvasHost, region, source);

        var previous = children.Select(el => el.Visibility).ToArray();
        var shotWas = screenshot.Visibility;
        SD.Bitmap? dest = null;
        try
        {
            if (!anyHighlighter)
            {
                screenshot.Visibility = Visibility.Hidden;
                canvasHost.UpdateLayout();
                return BitmapEffects.CopyRenderedPixels(
                    BitmapEffects.RenderTarget(canvasHost, region, source, sourceTiles: sourceTiles), Int32Rect.Empty);
            }
            canvasHost.UpdateLayout();
            var layers = children.Where(el => el.Visibility == Visibility.Visible)
                .Select(el => (Mark: el, Crop: OverlayRegion(canvasHost, annotations, el, region)))
                .Where(layer => !layer.Crop.IsEmpty).ToList();
            foreach (var el in children) el.Visibility = Visibility.Hidden;
            screenshot.Visibility = sourceTiles is null ? Visibility.Visible : Visibility.Hidden;
            canvasHost.UpdateLayout();
            var target = BitmapEffects.RenderTarget(canvasHost, region, source, sourceTiles: sourceTiles);
            dest = BitmapEffects.CopyRenderedPixels(target, Int32Rect.Empty);

            screenshot.Visibility = Visibility.Hidden;
            var batch = new List<(UIElement Mark, Int32Rect Crop)>();
            void BlendBatch()
            {
                if (batch.Count == 0) return;
                canvasHost.UpdateLayout();
                // Changing the WPF target size can change antialiased edges.
                // Keep the original pixel grid, render disjoint marks together,
                // and convert only the pixels under each mark to straight ARGB.
                BitmapEffects.RenderTarget(canvasHost, region, reuse: target);
                foreach (var (mark, crop) in batch)
                {
                    using var overlay = BitmapEffects.CopyRenderedPixels(target, crop);
                    Composite(dest, overlay, IsHighlighter(mark), offset: new SD.Point(crop.X, crop.Y));
                    mark.Visibility = Visibility.Hidden;
                }
                batch.Clear();
            }

            foreach (var layer in layers)
            {
                if (batch.Any(entry => Intersects(entry.Crop, layer.Crop))) BlendBatch();
                layer.Mark.Visibility = Visibility.Visible;
                batch.Add(layer);
            }
            BlendBatch();

            return dest;
        }
        catch
        {
            dest?.Dispose();
            throw;
        }
        finally
        {
            screenshot.Visibility = shotWas;
            for (int i = 0; i < children.Count; i++)
                children[i].Visibility = previous[i];
        }
    }

    private static bool Intersects(Int32Rect a, Int32Rect b) =>
        a.X < b.X + b.Width && b.X < a.X + a.Width && a.Y < b.Y + b.Height && b.Y < a.Y + a.Height;

    private static Int32Rect OverlayRegion(FrameworkElement host, Canvas annotations, UIElement mark, Rect region)
    {
        // The editor's overlay parents are transparent. A painted background,
        // effect, or scaled viewbox can affect pixels outside the mark's ink.
        static bool Clear(Brush? brush) => brush is null or SolidColorBrush { Color.A: 0 };
        if (host is not Panel panel || !Clear(panel.Background) || !Clear(annotations.Background) ||
            host.Effect != null || annotations.Effect != null || mark.Effect != null ||
            region.Width != (int)region.Width || region.Height != (int)region.Height)
            return new Int32Rect(0, 0, (int)region.Width, (int)region.Height);

        var bounds = VisualTreeHelper.GetDescendantBounds(mark);
        if (bounds.IsEmpty) return Int32Rect.Empty;
        bounds = mark.TransformToAncestor(host).TransformBounds(bounds);
        // Round outwards on the export pixel grid, with room for antialiasing.
        bounds.Offset(-region.X, -region.Y);
        bounds.Inflate(2 + region.Width / 1024, 2 + region.Height / 1024);
        bounds.Intersect(new Rect(region.Size));
        if (bounds.IsEmpty || bounds.Width <= 0 || bounds.Height <= 0) return Int32Rect.Empty;
        int x = (int)Math.Floor(bounds.Left), y = (int)Math.Floor(bounds.Top);
        return new Int32Rect(x, y, (int)Math.Ceiling(bounds.Right) - x, (int)Math.Ceiling(bounds.Bottom) - y);
    }

    /// <summary>
    /// Everything painted BELOW <paramref name="target"/>: the screenshot plus every
    /// annotation under it, exactly as the live canvas shows them. Survey's
    /// mix-blend-mode:multiply blends a highlighter against the page AND every earlier
    /// sibling in the same SVG (svgAnnotationRenderers.jsx:272; the SVG root sets no
    /// isolation), so this - not the bare screenshot - is a highlighter's backdrop.
    /// </summary>
    public static SD.Bitmap BackdropUnder(
        FrameworkElement canvasHost, UIElement screenshot, Canvas annotations, UIElement? target,
        Rect region, Rect source)
    {
        var children = annotations.Children.Cast<UIElement>().ToList();
        int limit = target is null ? children.Count : children.IndexOf(target);
        if (limit < 0) limit = children.Count;
        var previous = children.Select(el => el.Visibility).ToArray();
        var shotWas = screenshot.Visibility;
        try
        {
            screenshot.Visibility = Visibility.Visible;
            for (int i = limit; i < children.Count; i++)
                children[i].Visibility = Visibility.Hidden;
            canvasHost.UpdateLayout();
            return BitmapEffects.RenderVisual(canvasHost, region, source);
        }
        finally
        {
            screenshot.Visibility = shotWas;
            for (int i = 0; i < children.Count; i++)
                children[i].Visibility = previous[i];
            canvasHost.UpdateLayout();
        }
    }

    /// <summary>
    /// Live-preview paint for the in-flight highlighter polyline: the whole screenshot
    /// multiplied by the highlighter colour, mapped 1:1 onto the canvas. Survey's drag
    /// preview already carries mixBlendMode:'multiply' at the colour and width the commit
    /// will use (SVGAnnotationLayer.jsx:5028-5039), so the stroke must not change
    /// appearance on release. Composited once at pointer-down, then only re-clipped.
    /// </summary>
    public static Brush PreviewBrush(SD.Bitmap screenshot, Color color, Rect? region = null, Rect? visible = null)
    {
        if (screenshot.Width < 1 || screenshot.Height < 1)
            return new SolidColorBrush(color);
        using var dest = screenshot.Clone(
            new SD.Rectangle(0, 0, screenshot.Width, screenshot.Height), SDPixel.Format32bppArgb);
        Composite(dest, null, multiply: true, color);
        Rect image = region ?? new Rect(0, 0, dest.Width, dest.Height);
        if (visible is not Rect workspace || image.Contains(workspace))
            return BlendBrush(dest, image);

        workspace.Union(image);
        var drawing = new DrawingGroup();
        using (var dc = drawing.Open())
        {
            dc.DrawGeometry(new SolidColorBrush(color), null, new CombinedGeometry(GeometryCombineMode.Exclude,
                new RectangleGeometry(workspace), new RectangleGeometry(image)));
            dc.DrawImage(CaptureService.ToBitmapSource(dest), image);
        }
        var brush = new DrawingBrush(drawing)
        {
            ViewboxUnits = BrushMappingMode.Absolute, Viewbox = workspace,
            ViewportUnits = BrushMappingMode.Absolute, Viewport = workspace,
        };
        RenderOptions.SetBitmapScalingMode(brush, BitmapScalingMode.HighQuality);
        return brush;
    }

    public static bool IsHighlighter(UIElement el) =>
        el is FrameworkElement fe && fe.Tag is AnnotationData meta &&
        meta.Type == AnnotationData.TypeHighlighter;

    /// <summary>
    /// Live canvas fill: the Path is clipped to the ink, and the fill is the crop of
    /// <paramref name="backdrop"/> under it multiplied by the highlighter color - the same
    /// CSS formula Flatten uses. Pass the composite from <see cref="BackdropUnder"/> so the
    /// blend sees the annotations below the ink, not just the page. Rebuild after a move;
    /// Flatten remains authoritative.
    /// </summary>
    public static void ApplyLiveFill(System.Windows.Shapes.Path ink, SD.Bitmap backdrop, Color color, Point origin = default)
    {
        if (ink.Data is null)
        {
            ink.Fill = new SolidColorBrush(color);
            return;
        }

        Rect bounds = ink.Data.Bounds;
        if (bounds.Width < 1 || bounds.Height < 1 || backdrop.Width < 1)
        {
            ink.Fill = new SolidColorBrush(color);
            return;
        }

        int x = (int)Math.Floor(bounds.X - origin.X);
        int y = (int)Math.Floor(bounds.Y - origin.Y);
        int w = Math.Max(1, (int)Math.Ceiling(bounds.Width) + 1);
        int h = Math.Max(1, (int)Math.Ceiling(bounds.Height) + 1);
        var crop = new SD.Rectangle(x, y, w, h);
        crop.Intersect(new SD.Rectangle(0, 0, backdrop.Width, backdrop.Height));
        if (crop.Width < 1 || crop.Height < 1)
        {
            ink.Fill = new SolidColorBrush(color);
            return;
        }

        using var dest = backdrop.Clone(crop, SDPixel.Format32bppArgb);
        Composite(dest, null, multiply: true, color);
        ink.Fill = BlendBrush(dest, new Rect(crop.X + origin.X, crop.Y + origin.Y, crop.Width, crop.Height));
    }

    /// <summary>
    /// The blended crop, mapped 1:1 onto <paramref name="viewport"/> in canvas coordinates.
    /// Survey's blend is evaluated by the browser per DEVICE pixel, so the pixels under a
    /// highlight are exactly as crisp as the pixels beside it at any zoom. WPF resamples this
    /// bitmap through the zoom transform instead, so it must at least use the SAME filter as
    /// the page underneath (EditorWindow.SetBaseTiles pins BaseTiles to HighQuality/Fant);
    /// on the default Linear filter the highlighted band was visibly softer than its
    /// surroundings at every zoom other than 100%.
    ///
    /// With that filter matched, WinShot is already at parity and must NOT chase Survey further
    /// by rebuilding the backdrop at zoom*dpi. Survey blends against a re-rasterisable PDF, so a
    /// device-scale composite there recovers real detail. WinShot's backdrop is a fixed-
    /// resolution SCREENSHOT: this bitmap is one pixel per source pixel on an integral viewport
    /// origin - the identical grid and scale as BaseTiles - so both reach the screen through
    /// exactly ONE Fant resample. Compositing at device scale would upsample source pixels that
    /// hold no extra detail and then resample the result, i.e. two filters instead of one, and
    /// would force a full re-composite on every wheel tick. Measured at parity in the render
    /// harness (ink-eraser-audit.txt: HL-FIDELITY dy=0 meanAbsErr=0.02, worstPixelErr=1 against
    /// the exact CSS multiply; audit-highlighter-zoom300-HighQuality.png shows highlighted
    /// glyphs as crisp as their unhighlighted neighbours).
    /// </summary>
    private static ImageBrush BlendBrush(SD.Bitmap blended, Rect viewport)
    {
        var brush = new ImageBrush(CaptureService.ToBitmapSource(blended))
        {
            Stretch = Stretch.Fill,
            ViewportUnits = BrushMappingMode.Absolute,
            Viewport = viewport,
            AlignmentX = AlignmentX.Left,
            AlignmentY = AlignmentY.Top,
        };
        RenderOptions.SetBitmapScalingMode(brush, BitmapScalingMode.HighQuality);
        return brush;
    }

    /// <summary>Unit-testable pixel formula for one channel.</summary>
    public static byte MultiplyChannel(byte backdrop, byte source, byte sourceAlpha)
    {
        double a = sourceAlpha / 255.0;
        double cs = source / 255.0;
        double cb = backdrop / 255.0;
        return (byte)Math.Clamp(Math.Round(255 * cb * (1 - a + a * cs)), 0, 255);
    }

    // Graphics.Clear rounds through premultiplied alpha. Ask GDI+ for its
    // exact rounded color once instead of allocating a full-size overlay.
    private static int ClearedColor(Color color)
    {
        using var pixel = new SD.Bitmap(1, 1, SDPixel.Format32bppArgb);
        using (var g = SD.Graphics.FromImage(pixel))
            g.Clear(SD.Color.FromArgb(color.A, color.R, color.G, color.B));
        return pixel.GetPixel(0, 0).ToArgb();
    }

    private static unsafe void Composite(SD.Bitmap dest, SD.Bitmap? overlay, bool multiply,
        Color solid = default, SD.Point? offset = null)
    {
        int w = overlay?.Width ?? dest.Width, h = overlay?.Height ?? dest.Height;
        if (offset is null && (w != dest.Width || h != dest.Height))
            throw new ArgumentException("Overlay must match dest size.");

        var bounds = new SD.Rectangle(0, 0, w, h);
        var destBounds = new SD.Rectangle(offset ?? SD.Point.Empty, bounds.Size);
        var destData = dest.LockBits(destBounds, SD.Imaging.ImageLockMode.ReadWrite, SDPixel.Format32bppArgb);
        SD.Imaging.BitmapData? overData = null;
        try
        {
            overData = overlay?.LockBits(bounds, SD.Imaging.ImageLockMode.ReadOnly, SDPixel.Format32bppArgb);
            int ink = overlay == null ? ClearedColor(solid) : 0;
            for (int y = 0; y < h; y++)
            {
                int* d = (int*)((byte*)destData.Scan0 + y * destData.Stride);
                int* o = overData == null ? null : (int*)((byte*)overData.Scan0 + y * overData.Stride);
                int x = 0;
                if (Avx2.IsSupported)
                {
                    var mask = Vector256.Create(255);
                    for (; x <= w - 8; x += 8)
                    {
                        var src = o == null ? Vector256.Create(ink) : Avx.LoadVector256(o + x);
                        var alpha = src >>> 24;
                        if (alpha == Vector256<int>.Zero) continue;
                        var dst = Avx.LoadVector256(d + x);
                        var blue = Blend(dst & mask, src & mask, alpha, multiply);
                        var green = Blend((dst >>> 8) & mask, (src >>> 8) & mask, alpha, multiply);
                        var red = Blend((dst >>> 16) & mask, (src >>> 16) & mask, alpha, multiply);
                        var result = blue | (green << 8) | (red << 16) | Vector256.Create(-1 << 24);
                        Avx.Store(d + x, Vector256.ConditionalSelect(Vector256.Equals(alpha, Vector256<int>.Zero), dst, result));
                    }
                }

                for (; x < w; x++)
                {
                    int src = o == null ? ink : o[x];
                    int a = src >>> 24;
                    if (a == 0) continue;
                    int dst = d[x], result = -1 << 24;
                    for (int shift = 0; shift < 24; shift += 8)
                    {
                        int b = (dst >> shift) & 255, s = (src >> shift) & 255;
                        int channel = multiply
                            ? (b * (65025 - a * (255 - s)) + 32512) / 65025
                            : (b * (255 - a) + s * a + 127) / 255;
                        result |= channel << shift;
                    }
                    d[x] = result;
                }
            }
        }
        finally
        {
            try { if (overData != null) overlay!.UnlockBits(overData); }
            finally { dest.UnlockBits(destData); }
        }
    }

    // Numerators fit in 24 bits. The odd divisors put every result at least
    // 1/(2*65025) away from a half, more than half a float ULP even at 255.
    private static Vector256<int> Blend(Vector256<int> b, Vector256<int> s, Vector256<int> a, bool multiply)
    {
        var full = Vector256.Create(255);
        var numerator = multiply ? b * (Vector256.Create(65025) - a * (full - s)) : b * (full - a) + s * a;
        return Avx.ConvertToVector256Int32(Avx.ConvertToVector256Single(numerator) /
            Vector256.Create(multiply ? 65025f : 255f));
    }
}
