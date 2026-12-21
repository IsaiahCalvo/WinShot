using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Shapes;
using WinShot.Core;
using WinShot.Ocr;
using SD = System.Drawing;

namespace WinShot.Editor;

public partial class EditorWindow
{
    private sealed record ConcealRead(SD.Bitmap Source, SD.Rectangle Region)
    {
        public int[][]? Boxes { get; set; }
    }
    private readonly ConditionalWeakTable<Rectangle, ConcealRead> _concealReads = new();

    private AnnotationData CreateConcealMark(Rect bounds)
    {
        var mark = AnnotationData.ForRedaction(bounds, _redactStyle, Redaction.DefaultStrength, _activeRedactSeed);
        Redaction.SetMode(mark, _redactStyle, _redactTextOnly);
        if (_redactStyle == RedactStyle.Pixelate) mark.PixelateSize = _redactDegree;
        if (_redactStyle is RedactStyle.BlurSmooth or RedactStyle.BlurSecure) mark.BlurRadius = _redactDegree;
        return mark;
    }

    private SD.Rectangle[] _lastEraseMasks = [], _lastOpaqueMasks = [];

    private void RefreshConcealNeighbors()
    {
        var erase = CollectConcealMasks(RedactStyle.Erase);
        var opaque = CollectConcealMasks(RedactStyle.BlackOut);
        bool opaqueChanged = !opaque.SequenceEqual(_lastOpaqueMasks);
        bool eraseChanged = !erase.SequenceEqual(_lastEraseMasks);
        _lastOpaqueMasks = opaque;
        _lastEraseMasks = erase;
        if (!opaqueChanged && !eraseChanged) return;
        foreach (var element in AnnotationCanvas.Children.OfType<Rectangle>())
            if (element.Tag is AnnotationData { Type: AnnotationData.TypeRedact } mark &&
                (opaqueChanged || Redaction.Mode(mark) == RedactStyle.Erase))
                RefreshRedaction(element);
    }

    private void ChangeConcealSelection(Action<AnnotationData> change)
    {
        if (SelectedIsLocked || _selected is not Rectangle element ||
            element.Tag is not AnnotationData { Type: AnnotationData.TypeRedact } before) return;
        var after = before.Clone();
        change(after);
        void Apply(AnnotationData value)
        {
            element.Tag = value;
            if (value.TextRects is null) _concealReads.Remove(element);
            RefreshRedaction(element);
        }
        Push(new EditorAction(undo: () => Apply(before), redo: () => Apply(after)));
    }

    private SD.Rectangle[] CollectConcealMasks(RedactStyle? mode = null) => AnnotationCanvas.Children.OfType<Rectangle>()
        .Where(r => r.Tag is AnnotationData { Type: AnnotationData.TypeRedact } mark &&
            (mode is null || Redaction.Mode(mark) == mode))
        .SelectMany(r => Redaction.Masks((AnnotationData)r.Tag,
            AnnotationFactory.PixelBounds(RedactionBounds(r, (AnnotationData)r.Tag)), pendingBlackout: true))
        .ToArray();

    private void QueueConcealOcr(Rectangle element, AnnotationData mark, SD.Rectangle region)
    {
        var read = new ConcealRead(_source, region);
        bool tracked = _concealReads.TryGetValue(element, out var previous);
        if (tracked && ReferenceEquals(previous!.Source, _source) && previous.Region == region)
        {
            mark.TextRects ??= previous.Boxes;
            return;
        }
        _concealReads.Remove(element);
        _concealReads.Add(element, read);
        if (!tracked && mark.TextRects is not null)
        {
            read.Boxes = mark.TextRects;
            return;
        }
        mark.TextRects = null;
        _ = ReadConcealWordsAsync(element, read);
    }

    private async Task ReadConcealWordsAsync(Rectangle element, ConcealRead read)
    {
        using var job = App.HoldWorkerJob();
        bool Current() => !_closed && ReferenceEquals(_source, read.Source) &&
            AnnotationCanvas.Children.Contains(element) && _concealReads.TryGetValue(element, out var latest) &&
            ReferenceEquals(latest, read) && element.Tag is AnnotationData { TextOnly: true } meta &&
            AnnotationFactory.PixelBounds(RedactionBounds(element, meta)) == read.Region;

        // Coalesce pointer moves before taking a snapshot for the OCR worker.
        await Task.Delay(120);
        if (!Current()) return;
        var inside = SD.Rectangle.Intersect(read.Region, new SD.Rectangle(0, 0, _source.Width, _source.Height));
        try
        {
            SD.Rectangle[] words = [];
            if (inside.Width > 0 && inside.Height > 0)
            {
                using var crop = Redaction.Crop(_source, inside);
                words = await OcrService.ConcealWordBoxesAsync(crop);
            }
            if (!Current()) return;
            var mark = (AnnotationData)element.Tag;
            mark.TextRects = read.Boxes = words.Select(r => new[] { r.X + inside.X - read.Region.X,
                r.Y + inside.Y - read.Region.Y, r.Width, r.Height }).ToArray();
            if (words.Length == 0) App.Toast("Text only", "No text found in that area.");
            RefreshAllRedactions();
        }
        catch (Exception ex)
        {
            if (!Current()) return;
            Log.Error("Text-only OCR failed", ex);
            App.Toast("Text only", ex is OcrUnavailableException ? ex.Message : "WinShot could not read that area.");
        }
    }

    private List<(Rectangle Mark, Brush Fill)> SuppressConcealedMagnifierSamples()
    {
        var masks = CollectConcealMasks();
        var hidden = new List<(Rectangle, Brush)>();
        if (masks.Length == 0) return hidden;
        foreach (var magnifier in AnnotationCanvas.Children.OfType<Rectangle>())
        {
            if (magnifier.Tag is not AnnotationData { Type: AnnotationData.TypeMagnifier } meta) continue;
            var sample = MagnifierLayout.SourceRegion(RedactionBounds(magnifier, meta),
                MagnifierFocus(meta), meta.Zoom ?? MagnifierLayout.DefaultScale);
            if (!masks.Any(r => sample.IntersectsWith(new Rect(r.X, r.Y, r.Width, r.Height)))) continue;
            hidden.Add((magnifier, magnifier.Fill));
            magnifier.Fill = Brushes.Black;
        }
        return hidden;
    }

    private List<(Rectangle Mark, Brush Fill, int ZIndex)> ApplyExportBlackouts(bool sanitized)
    {
        var original = new List<(Rectangle, Brush, int)>();
        foreach (var element in AnnotationCanvas.Children.OfType<Rectangle>())
        {
            if (element.Tag is not AnnotationData { Type: AnnotationData.TypeRedact } mark ||
                (!sanitized && Redaction.Mode(mark) != RedactStyle.BlackOut)) continue;
            var pixelBounds = AnnotationFactory.PixelBounds(RedactionBounds(element, mark));
            if (pixelBounds.Width <= 0 || pixelBounds.Height <= 0) continue;
            var geometry = new GeometryGroup { FillRule = FillRule.Nonzero };
            foreach (var box in Redaction.Masks(mark, pixelBounds, pendingBlackout: true))
                geometry.Children.Add(new RectangleGeometry(new Rect(box.X - pixelBounds.X,
                    box.Y - pixelBounds.Y, box.Width, box.Height)));
            original.Add((element, element.Fill, System.Windows.Controls.Panel.GetZIndex(element)));
            element.Fill = new DrawingBrush(new GeometryDrawing(Brushes.Black, null, geometry))
            {
                ViewboxUnits = BrushMappingMode.Absolute,
                Viewbox = new Rect(0, 0, pixelBounds.Width, pixelBounds.Height),
                Stretch = Stretch.Fill,
            };
            System.Windows.Controls.Panel.SetZIndex(element, int.MaxValue);
        }
        return original;
    }
}
