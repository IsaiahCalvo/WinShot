using System.Buffers;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using SD = System.Drawing;

namespace WinShot.Ocr;

public static partial class OcrService
{
    private sealed record Reading(string Text, List<OcrTextWord> Words);
    private sealed record Pass(List<Reading> Lines, double Score, double Tilt = 0);

    private static SD.Rectangle ReadingBounds(Reading line)
    {
        if (line.Words.Count == 0) return SD.Rectangle.Empty;
        SD.Rectangle union = line.Words[0].Box;
        for (int i = 1; i < line.Words.Count; i++)
            union = SD.Rectangle.Union(union, line.Words[i].Box);
        return union;
    }

    private static List<Reading> FilterLinesInsideQr(List<Reading> lines, IReadOnlyList<SD.Rectangle> qrBoxes) =>
        FilterLinesInsideQrBoxes(lines, ReadingBounds, qrBoxes);

    // Mask the symbol only. Leave labels in its quiet zone intact.
    internal static BgraSnapshot WithoutQr(BgraSnapshot snapshot, QrDetection qr)
    {
        var area = qr.Bounds;
        area.Intersect(new SD.Rectangle(0, 0, snapshot.Width, snapshot.Height));
        var (blue, green, red) = EdgeColour(snapshot.Pixels, snapshot.Width, snapshot.Height);
        var copy = snapshot.CreateCompatible();
        snapshot.Bytes.CopyTo(copy.Bytes);
        var pixels = copy.Pixels;
        for (int y = area.Top; y < area.Bottom; y++)
        for (int x = area.Left; x < area.Right; x++)
        {
            int i = (y * snapshot.Width + x) * 4;
            pixels[i] = blue;
            pixels[i + 1] = green;
            pixels[i + 2] = red;
        }
        return copy;
    }

    // Find the directions in the source BEFORE upscaling. Most images have just
    // one text block. On busy pages start with the full layout, then revisit
    // only blocks that are tilted or have substantial unread ink.
    private static async Task<List<Reading>> ReadDirectionsAsync(OcrEngine engine, BgraSnapshot source, bool layout,
        QrDetection? barcode = null)
    {
        var page = new SD.Rectangle(0, 0, source.Width, source.Height);
        var (b, g, r) = EdgeColour(source.Pixels, page.Width, page.Height);
        var background = new Rgb(r, g, b);
        using var masked = barcode is { } qr ? WithoutQr(source, qr) : null;
        source = masked ?? source;

        var blocks = DetectBlocks(source, background, out bool blank, out bool isolated, out bool shaded, out bool complete);
        if (blank) return [];
        bool possibleIcon = blocks.Count == 0 || (isolated && blocks[0].Glyphs.Length <= 2);
        if ((shaded || possibleIcon) && !HasStrokes(source)) return [];
        var original = source;
        using var local = shaded ? LocalContrast(source) : null;
        if (local != null)
        {
            var localBlocks = FindBlocks(local, new Rgb(255, 255, 255), out _, out bool single, out _);
            if (localBlocks.Count > 0)
            {
                source = local;
                background = new Rgb(255, 255, 255);
                blocks = localBlocks;
                isolated = single;
            }
        }

        double scale = layout ? LayoutOcrScale(page.Width, page.Height) : InitialOcrScale(page.Width, page.Height);
        bool dark = background.Red * 299 + background.Green * 587 + background.Blue * 114 < 128000;
        var lines = new List<Reading>();
        // A few distinct callouts can all be legible on their own. Avoid a
        // redundant page read only when every detected component belongs to
        // a block and every block yields a complete line. Keep the original
        // full-scale layout for uncertain pages and all word-selection calls.
        Dictionary<Block, Pass>? prepared = null;
        if (!layout && !shaded && complete && blocks.Count is >= 2 and <= 8 &&
            blocks.All(b => b.Glyphs.Length >= 7 && b.Size >= 12) &&
            blocks.Any(b => b.Bounds.Height >= b.Bounds.Width))
        {
            prepared = new();
            foreach (var block in blocks)
            {
                int angle = FindAngle(block, source, background);
                var pass = await ReadBlockAsync(engine, source, block, background, angle, dark);
                prepared.Add(block, pass);
                if (!StrongReading(pass, block)) break;
                lines.Add(pass.Lines[0]);
            }
            if (lines.Count == blocks.Count) return ReadingOrder(lines);
            lines.Clear();
        }
        if (!isolated)
        {
            var initial = await ReadPassAsync(engine, source, page, background, 0, scale, false);
            if (blocks.Count == 0)
                return (await ReadPageAsync(engine, source, background, scale, initial)).Lines;
            lines = initial.Lines;
        }

        int revisited = 0;
        var pending = new Queue<Block>(blocks);
        while (pending.TryDequeue(out var block))
        {
            var rect = block.Bounds;
            var covered = lines.SelectMany(l => l.Words).Where(w => w.Box.IntersectsWith(rect)).ToArray();
            int alreadyRead = block.Glyphs.Count(glyph => covered.Any(w => w.Text.Length > 1 && w.Box.Contains(Center(glyph))));
            bool wellCovered = alreadyRead >= block.Glyphs.Length * .85 && block.Glyphs.Length - alreadyRead < 3;
            if (wellCovered && covered.Count(w => GoodCasing(w.Text)) >= covered.Length * .75 &&
                rect.Width >= rect.Height) continue;

            // Limit expensive retries on a page full of icons. Already-read
            // blocks do not consume this budget.
            if (revisited++ >= 32) break;
            Pass? best = null;
            if (prepared == null || !prepared.TryGetValue(block, out best))
            {
                int angle = FindAngle(block, source, background);
                if (block.Glyphs.Length <= 2)
                    best = await ReadTagAsync(engine, source, block, background, angle, dark);
                best ??= await ReadBlockAsync(engine, source, block, background, angle, dark);
            }
            if (best.Lines.Count == 0 || (lines.Count > 0 && best.Score < 2)) continue;

            // A pass can read one line but miss the next. Re-group only
            // unclaimed pieces, requiring progress to avoid retrying the
            // same block. These retries share the page's 32-block budget.
            var recognized = best.Lines.SelectMany(l => l.Words).ToArray();
            var remaining = block.Glyphs.Where(g => !recognized.Any(w => w.Box.Contains(Center(g)))).ToList();
            if (remaining.Count >= 3 && remaining.Count <= block.Glyphs.Length - 2)
            {
                foreach (var residual in GroupPieces(remaining, out _))
                    if (residual.Glyphs.Length >= 2 && residual.Size >= block.Size * .5)
                        pending.Enqueue(residual);
            }

            // Competing passes share the same source pixels. Replace only
            // those words, never an identical label elsewhere on the page.
            for (int i = lines.Count - 1; i >= 0; i--)
            {
                var words = lines[i].Words;
                // Windows can deskew the text but leave later boxes in the
                // deskewed frame. If one word anchors an identical line in
                // this block, replace all its boxes together.
                bool sameLine = best.Lines.Any(l => l.Text == lines[i].Text);
                if (words.RemoveAll(w => w.Box.IntersectsWith(rect) &&
                    block.Glyphs.Any(glyph => w.Box.Contains(Center(glyph)) &&
                        recognized.Any(hit => hit.Box.Contains(Center(glyph))))) == 0) continue;
                if (sameLine || words.Count == 0) lines.RemoveAt(i);
                else lines[i] = new Reading(string.Join(" ", words.Select(w => w.Text)), words);
            }
            lines.AddRange(best.Lines);
        }
        if (lines.SelectMany(l => l.Words).Sum(w => WordScore(w.Text)) < 2)
        {
            // Retry the original colours if local background removal also
            // removed part of the lettering.
            var retry = await ReadPageAsync(engine, original, new Rgb(r, g, b), scale);
            if (retry.Score >= 2) return retry.Lines;
        }
        return blocks.Count <= 1 ? lines : ReadingOrder(lines);
    }

    private static List<Reading> ReadingOrder(List<Reading> lines) =>
        lines.OrderBy(l => l.Words.Min(w => w.Box.Top))
            .ThenBy(l => l.Words.Min(w => w.Box.Left)).ToList();

    private readonly record struct Rgb(byte Red, byte Green, byte Blue);

    private static BgraSnapshot Canvas(int width, int height, Rgb background)
    {
        var canvas = BgraSnapshot.Rent(width, height);
        MemoryMarshal.Cast<byte, int>(canvas.Bytes).Fill(SD.Color.FromArgb(background.Red, background.Green, background.Blue).ToArgb());
        return canvas;
    }

    // Inverse map pixel centres so the same transform can map detected words
    // back to the original crop. Interpolate opaque BGRA channels independently.
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static void Draw(BgraSnapshot target, BgraSnapshot source, SD.Rectangle crop,
        double x, double y, double angle, double scale, bool emptyCanvas = true)
    {
        double c = Math.Cos(angle * Math.PI / 180), s = Math.Sin(angle * Math.PI / 180);
        double rx = (Math.Abs(c) * crop.Width + Math.Abs(s) * crop.Height) * scale / 2;
        double ry = (Math.Abs(s) * crop.Width + Math.Abs(c) * crop.Height) * scale / 2;
        int left = Math.Max(0, (int)(x - rx)), right = Math.Min(target.Width, (int)Math.Ceiling(x + rx));
        int top = Math.Max(0, (int)(y - ry)), bottom = Math.Min(target.Height, (int)Math.Ceiling(y + ry));
        double cx = crop.Left + crop.Width * .5, cy = crop.Top + crop.Height * .5;
        c /= scale;
        s /= scale;
        var input = source.Pixels;
        if (emptyCanvas && angle == 0 && scale == 1 && crop.Width == source.Width && crop.Height == source.Height)
        {
            int dx = (int)(x - cx), dy = (int)(y - cy);
            for (int row = 0; row < source.Height; row++)
                Buffer.BlockCopy(input, row * source.Width * 4, target.Pixels,
                    ((row + dy) * target.Width + dx) * 4, source.Width * 4);
            return;
        }
        var output = target.Pixels;
        // Most samples in a rotated label are flat background. Compare all
        // 16 filter inputs to the canvas colour before doing any cubic maths.
        uint background = BitConverter.ToUInt32(output);
        var fill = Vector128.Create(background).AsByte();
        int stride = source.Width * 4;
        // A full page can be mostly blank. For an upright pass identify the
        // source ink bounds once per row so the cubic loop can skip blank spans.
        (int First, int Last)[]? inkRows = null;
        double[]? columns = null;
        if (emptyCanvas && s == 0 && (long)(bottom - top) * (right - left) >= 64000)
        {
            inkRows = new (int, int)[crop.Height];
            for (int row = crop.Top; row < crop.Bottom; row++)
            {
                var pixels = MemoryMarshal.Cast<byte, uint>(input.AsSpan(row * stride + crop.Left * 4, crop.Width * 4));
                int first = pixels.IndexOfAnyExcept(background);
                inkRows[row - crop.Top] = first < 0 ? (int.MaxValue, int.MinValue)
                    : (crop.Left + first, crop.Left + pixels.LastIndexOfAnyExcept(background));
            }
            columns = new double[right - left];
            double u = cx + (left + .5 - x) * c;
            for (int col = 0; col < columns.Length; col++, u += c) columns[col] = u;
        }
        if ((long)(bottom - top) * (right - left) >= 64000 && bottom > top)
            Parallel.For(top, bottom, DrawRow);
        else
            for (int row = top; row < bottom; row++) DrawRow(row);

        [MethodImpl(MethodImplOptions.AggressiveOptimization)]
        void DrawRow(int row)
        {
            double v = cy + (left + .5 - x) * s + (row + .5 - y) * c;
            int startCol = left, endCol = right;
            double u = cx + (left + .5 - x) * c - (row + .5 - y) * s;
            if (inkRows is not null && columns is not null)
            {
                if (v < crop.Top || v >= crop.Bottom) return;
                int iy = (int)Math.Floor(v - .5);
                int first = int.MaxValue, last = int.MinValue;
                for (int j = -1; j <= 2; j++)
                {
                    var ink = inkRows[Math.Clamp(iy + j, crop.Top, crop.Bottom - 1) - crop.Top];
                    first = Math.Min(first, ink.First);
                    last = Math.Max(last, ink.Last);
                }
                if (first > last) return;
                int start = LowerBound(columns, first - 1.5);
                startCol = left + start;
                endCol = left + LowerBound(columns, last + 2.5);
                if (startCol >= endCol) return;
                u = columns[start];
            }
            // On axis-aligned rows one set of cubic weights stays constant.
            // Keep the same Mitchell filter at scale 1, including quarter turns.
            Vector4 fixedY = s == 0 ? Weights((float)(v - .5 - Math.Floor(v - .5))) : default;
            for (int col = startCol; col < endCol; col++, u += c, v += s)
            {
                if (u < crop.Left || u >= crop.Right || v < crop.Top || v >= crop.Bottom) continue;
                double sx = u - .5, sy = v - .5;
                int ix = (int)Math.Floor(sx), iy = (int)Math.Floor(sy);
                if (emptyCanvas && ix > crop.Left && ix + 2 < crop.Right && iy > crop.Top && iy + 2 < crop.Bottom)
                {
                    int start = (iy - 1) * stride + (ix - 1) * 4;
                    if (Vector128.LoadUnsafe(ref input[start]) == fill &&
                        Vector128.LoadUnsafe(ref input[start + stride]) == fill &&
                        Vector128.LoadUnsafe(ref input[start + 2 * stride]) == fill &&
                        Vector128.LoadUnsafe(ref input[start + 3 * stride]) == fill) continue;
                }
                var wx = Weights((float)(sx - ix));
                var wy = s == 0 ? fixedY : Weights((float)(sy - iy));
                int x0 = Math.Clamp(ix - 1, crop.Left, crop.Right - 1);
                int x1 = Math.Max(ix, crop.Left);
                int x2 = Math.Min(ix + 1, crop.Right - 1);
                int x3 = Math.Min(ix + 2, crop.Right - 1);
                Vector4 color = default;
                for (int j = 0; j < 4; j++)
                {
                    int start = Math.Clamp(iy + j - 1, crop.Top, crop.Bottom - 1) * source.Width;
                    var line = Pixel(input, start + x0) * wx.X + Pixel(input, start + x1) * wx.Y +
                               Pixel(input, start + x2) * wx.Z + Pixel(input, start + x3) * wx.W;
                    color += line * wy[j];
                }
                int dst = (row * target.Width + col) * 4;
                color = Vector4.Clamp(color + new Vector4(.5f), Vector4.Zero, new Vector4(255));
                output[dst] = (byte)color.X;
                output[dst + 1] = (byte)color.Y;
                output[dst + 2] = (byte)color.Z;
            }
        }
    }

    private static int LowerBound(double[] values, double value)
    {
        int lo = 0, hi = values.Length;
        while (lo < hi)
        {
            int mid = lo + (hi - lo) / 2;
            if (values[mid] < value) lo = mid + 1;
            else hi = mid;
        }
        return lo;
    }

    // Mitchell-Netravali cubic (B = C = 1/3), retaining fine strokes and
    // matching the previous filter even for unscaled quarter turns.
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector4 Weights(float t)
    {
        float t2 = t * t, t3 = t2 * t;
        return new Vector4(1 - 9*t + 15*t2 - 7*t3, 16 - 36*t2 + 21*t3,
            1 + 9*t + 27*t2 - 21*t3, -6*t2 + 7*t3) / 18;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static Vector4 Pixel(byte[] data, int index)
    {
        int offset = index * 4;
        if (Sse41.IsSupported)
        {
            uint pixel = Unsafe.ReadUnaligned<uint>(ref data[offset]);
            return Sse2.ConvertToVector128Single(Sse41.ConvertToVector128Int32(Vector128.CreateScalar(pixel).AsByte())).AsVector4();
        }
        return new(data[offset], data[offset + 1], data[offset + 2], 0);
    }

    private static async Task<Pass> ReadPageAsync(OcrEngine engine, BgraSnapshot source,
        Rgb background, double scale, Pass? initial = null)
    {
        var page = new SD.Rectangle(0, 0, source.Width, source.Height);
        static bool Clean(Pass pass) => pass.Score >= 6 &&
            pass.Lines.SelectMany(l => l.Words).All(w => GoodCasing(w.Text)) &&
            pass.Lines.SelectMany(l => l.Words).Any(w => char.IsUpper(w.Text[0]) && w.Text.Length >= 3);

        var best = initial ?? new Pass([], double.NegativeInfinity);
        if (Clean(best)) return best;
        // Search the projection of local edges first. Thin lettering may not
        // have formed connected components at all. Cap speculative page reads
        // independently of the full-resolution first pass.
        var energy = new long[180];
        int angle = MeasureAngle(new Block(page, [], 0), source, background, energy);
        double zoom = Math.Min(scale, 1000.0 / Math.Max(page.Width, page.Height));
        // Opposites share projection energy. Try the refined axis first,
        // then the remaining axes in order of their existing coarse scores.
        int[] axes = [0, 90, 45, 135];
        var directions = axes.Where(d => d != angle).OrderByDescending(d => energy[d])
            .Prepend(angle).SelectMany(d => new[] { d, d + 180 });
        foreach (int direction in directions)
        {
            var pass = await ReadPassAsync(engine, source, page, background, direction, zoom, true);
            if (Clean(pass)) return pass;
            if (pass.Score > best.Score) best = pass;
            if (direction == angle + 180 && best.Score >= 7 &&
                best.Lines.SelectMany(l => l.Words).All(w => GoodCasing(w.Text))) break;
        }
        return best;
    }

    // The recognizer has no confidence field. Require a complete, nearly
    // level line of normally cased words before trusting its direction.
    // Short tags, numbers and mixed-case codes still need both readings.
    private static bool StrongReading(Pass pass, Block block)
    {
        if (pass.Score < 10 || pass.Tilt > 4 || pass.Lines.Count != 1) return false;
        var words = pass.Lines[0].Words;
        int letters = 0;
        bool title = false;
        foreach (var word in words)
        {
            string text = word.Text;
            if (text.Length < 3 || !GoodCasing(text) || !text.All(char.IsLetter)) return false;
            letters += text.Length;
            title |= char.IsUpper(text[0]) && char.IsLower(text[1]);
        }
        return title && letters >= 7 && letters >= block.Glyphs.Length * .85 &&
            block.Glyphs.All(g => words.Any(w => w.Box.Contains(Center(g))));
    }

    // Letter bottoms often share a baseline while the tops vary in height.
    // On cardinal axes the component boxes give us that signal for free.
    // This changes only the order of recognition, never the tie breaker.
    private static bool TryReverseFirst(Block block, int angle)
    {
        if (angle is not (0 or 90) || block.Glyphs.Length < 7) return false;
        int minTop = int.MaxValue, maxTop = int.MinValue;
        int minBottom = int.MaxValue, maxBottom = int.MinValue;
        foreach (var g in block.Glyphs)
        {
            int top = angle == 0 ? g.Top : -g.Right;
            int bottom = angle == 0 ? g.Bottom : -g.Left;
            minTop = Math.Min(top, minTop);
            maxTop = Math.Max(top, maxTop);
            minBottom = Math.Min(bottom, minBottom);
            maxBottom = Math.Max(bottom, maxBottom);
        }
        return maxTop - minTop <= block.Size * .1 && maxBottom - minBottom >= block.Size * .2;
    }

    private static async Task<Pass> ReadBlockAsync(OcrEngine engine, BgraSnapshot image, Block block,
        Rgb background, int angle, bool dark)
    {
        var rect = block.Bounds;
        // Fit a typical letter to ~48 pixels. Enlarging a whole square
        // screenshot to read one small diagonal label wastes most of the work.
        double zoom = Math.Clamp(48.0 / block.Size, .125, MaxInitialUpscale);
        rect.Inflate(3, 3);
        rect.Intersect(new SD.Rectangle(0, 0, image.Width, image.Height));
        // Reversing whole BGRA pixels is an exact half-turn. Reuse the
        // resampled crop and its padding instead of interpolating it twice.
        var (target, fitted) = RenderPass(image, rect, background, angle, zoom, dark, trimRows: true);
        using var targetLease = target;
        bool reversed = TryReverseFirst(block, angle);
        int chosenAngle = reversed ? angle + 180 : angle;
        if (reversed) ReversePixels(target);
        var best = await RecognizePassAsync(engine, target, rect, chosenAngle, fitted);
        if (StrongReading(best, block)) return best;
        ReversePixels(target);
        int otherAngle = reversed ? angle : angle + 180;
        var opposite = await RecognizePassAsync(engine, target, rect, otherAngle, fitted);
        if (opposite.Score > best.Score || (reversed && opposite.Score == best.Score))
        {
            best = opposite;
            chosenAngle = otherAngle;
        }
        // A digit inside a word can be a real code or a misread glyph.
        // Let the engine try a different glyph size instead of rewriting it.
        if (best.Lines.SelectMany(l => l.Words).Any(w =>
            w.Text.Any(char.IsLetter) && w.Text.Any(char.IsDigit)))
        {
            var alternate = await ReadPassAsync(engine, image, rect, background, chosenAngle, zoom * .7, dark);
            if (alternate.Score > best.Score) best = alternate;
        }
        if (angle == 90 && TryUnstack(block, image, background, out var strip))
        {
            using var stripLease = strip;
            var flat = await ReadPassAsync(engine, strip, new(0, 0, strip.Width, strip.Height),
                background, 0, zoom, dark);
            string text = string.Concat(flat.Lines.SelectMany(l => l.Words).Select(w => w.Text));
            if (text.Length == block.Glyphs.Length && text.All(char.IsLetterOrDigit)
                && flat.Score >= best.Score)
                best = new Pass([new Reading(text, [new(text, block.Bounds, 0)])], flat.Score);
        }
        if (best.Score < 3)
        {
            double retry = ShouldRetryLarger(rect.Width, rect.Height, zoom, out double larger) ? larger : zoom;
            foreach (int direction in new[] { angle, angle + 180 })
            {
                var enhanced = await ReadPassAsync(engine, image, rect, background, direction, retry, !dark);
                if (enhanced.Score > best.Score) best = enhanced;
            }
        }
        return best;
    }

    private static async Task<Pass?> ReadTagAsync(OcrEngine engine, BgraSnapshot source,
        Block block, Rgb background, int angle, bool dark)
    {
        var box = block.Bounds;
        double radians = angle * Math.PI / 180;
        double c = Math.Cos(radians), s = Math.Sin(radians);
        double minX = double.MaxValue, maxX = double.MinValue;
        double minY = double.MaxValue, maxY = double.MinValue;
        for (int y = box.Top; y < box.Bottom; y++)
        for (int x = box.Left; x < box.Right; x++)
        {
            if (Contrast(source.Pixels, y * source.Width + x, background) < 60) continue;
            double u = (x + .5) * c + (y + .5) * s;
            double v = (y + .5) * c - (x + .5) * s;
            minX = Math.Min(minX, u); maxX = Math.Max(maxX, u);
            minY = Math.Min(minY, v); maxY = Math.Max(maxY, v);
        }
        if (maxY - minY < 5 || maxX - minX < 5) return null;

        using var strip = Canvas(600, 336, background);
        // Windows often discards isolated two-character words. Give it the
        // same pixels in a longer line, in both directions and at several gaps.
        int[] gaps = [4, 11, 28];
        for (int row = 0; row < 6; row++)
        {
            float scale = (float)Math.Min((32 + 4 * (row % 3)) / (maxY - minY + 1), 90 / (maxX - minX + 1));
            float step = (float)((maxX - minX + 1) * scale + gaps[row % 3]);
            for (int i = -2; i <= 2; i++)
            {
                Draw(strip, source, box, 300 + i * step, 28 + row * 56, angle + (row >= 3 ? 180 : 0), scale, false);
            }
        }
        var read = await ReadPassAsync(engine, strip, new(0, 0, strip.Width, strip.Height), background, 0, 1, dark);
        var candidates = new List<string>();
        foreach (var line in read.Lines)
        {
            string text = string.Concat(line.Words.Select(w => w.Text));
            if (text.Length != 10 || !text.All(char.IsLetterOrDigit)) continue;
            string tag = text[..2];
            if (text != string.Concat(Enumerable.Repeat(tag, 5))) continue;
            candidates.Add(tag);
        }
        // A separated number is easily read as a letter in an unbroken run.
        // Prefer the narrow digit when the two readings disagree about it.
        string? match = candidates.GroupBy(t => t)
            .OrderByDescending(g => g.Key.All(ch => char.IsUpper(ch) || char.IsDigit(ch)))
            .ThenByDescending(g => g.Key.Contains('1') && candidates.Contains(g.Key.Replace('1', 'I')))
            .ThenByDescending(g => g.Count()).Select(g => g.Key).FirstOrDefault();
        return match == null ? null : new Pass([new Reading(match, [new(match, box, 0)])], 3);
    }

    private static bool GoodCasing(string text) =>
        text.All(char.IsLower) || text.All(char.IsUpper) || text.All(char.IsDigit) ||
        (char.IsUpper(text[0]) && text.Skip(1).All(char.IsLower));

    private static SD.Point Center(SD.Rectangle box) => new(box.X + box.Width / 2, box.Y + box.Height / 2);

    private static void ReversePixels(BgraSnapshot target) =>
        MemoryMarshal.Cast<byte, uint>(target.Bytes).Reverse();

    private static async Task<Pass> ReadPassAsync(OcrEngine engine, BgraSnapshot image, SD.Rectangle crop,
        Rgb background, int angle, double zoom, bool enhance)
    {
        var (target, fitted) = RenderPass(image, crop, background, angle, zoom, enhance);
        using (target) return await RecognizePassAsync(engine, target, crop, angle, fitted);
    }

    private static (BgraSnapshot Target, double Zoom) RenderPass(BgraSnapshot image, SD.Rectangle crop,
        Rgb background, int angle, double zoom, bool enhance, bool trimRows = false)
    {
        // Transform the entire crop about its centre. Reserve the margin
        // BEFORE choosing the scale, even for a diagonal of a large square.
        double radians = angle * Math.PI / 180;
        double c = Math.Cos(radians), s = Math.Sin(radians);
        double width = Math.Abs(c) * crop.Width + Math.Abs(s) * crop.Height;
        double height = Math.Abs(s) * crop.Width + Math.Abs(c) * crop.Height;
        int cap = (int)OcrEngine.MaxImageDimension;
        int pad = (int)Math.Clamp(Math.Max(width, height) * zoom * .04, 16, 48);
        zoom = Math.Min(zoom, (cap - 2 * pad) / Math.Max(width, height));
        int w = Math.Min(cap, (int)Math.Ceiling(width * zoom) + 2 * pad);
        int h = Math.Min(cap, (int)Math.Ceiling(height * zoom) + 2 * pad);
        var target = Canvas(w, h, background);
        try
        {
            Draw(target, image, crop, w * .5, h * .5, angle, zoom);
            if (enhance) EnhanceInto(target.Pixels, w, h, target.Pixels);
            if (trimRows && angle % 90 != 0)
                TrimEmptyRows(target, pad);
            return (target, zoom);
        }
        catch
        {
            target.Dispose();
            throw;
        }
    }

    // A diagonal label can leave hundreds of blank rows after deskewing.
    // Remove equal numbers from both ends to preserve the inverse transform.
    private static void TrimEmptyRows(BgraSnapshot image, int pad)
    {
        var pixels = MemoryMarshal.Cast<byte, int>(image.Bytes);
        int width = image.Width, height = image.Height;
        int first = pixels.IndexOfAnyExcept(pixels[0]);
        if (first < 0) return;
        int last = pixels.LastIndexOfAnyExcept(pixels[0]);
        int trim = Math.Min(first / width, height - 1 - last / width) - pad;
        if (trim >= 16) image.TrimRows(trim);
    }

    private static async Task<Pass> RecognizePassAsync(OcrEngine engine, BgraSnapshot target,
        SD.Rectangle crop, int angle, double zoom)
    {
        double radians = angle * Math.PI / 180;
        double c = Math.Cos(radians), s = Math.Sin(radians);
        double cx = crop.X + crop.Width * .5, cy = crop.Y + crop.Height * .5;
        int w = target.Width, h = target.Height;
        var result = await engine.RecognizeAsync(target);
        var lines = new List<Reading>();
        double score = 0;
        foreach (var line in result.Lines)
        {
            var words = new List<OcrTextWord>();
            foreach (var word in line.Words)
            {
                if (string.IsNullOrWhiteSpace(word.Text)) continue;
                // Inverse rotate the centre and project both half-axes. This
                // encloses all four corners, including at negative angles.
                var box = word.BoundingRect;
                double dx = box.X + box.Width / 2 - w * .5, dy = box.Y + box.Height / 2 - h * .5;
                double x = cx + (dx * c - dy * s) / zoom, y = cy + (dx * s + dy * c) / zoom;
                double bw = (Math.Abs(c) * box.Width + Math.Abs(s) * box.Height) / zoom;
                double bh = (Math.Abs(s) * box.Width + Math.Abs(c) * box.Height) / zoom;
                var mapped = ScaleWordBox(x - bw / 2, y - bh / 2, bw, bh, 1, crop);
                if (mapped.Width <= 0 || mapped.Height <= 0) continue;
                words.Add(new(word.Text, mapped, lines.Count));
                score += WordScore(word.Text);
            }
            if (words.Count > 0) lines.Add(new(line.Text, words));
        }
        double tilt = Math.Abs(Math.IEEERemainder(result.TextAngle ?? 0, 360));
        return new Pass(lines, lines.Count == 0 ? double.NegativeInfinity : score - Math.Min(tilt, 45) * .12, tilt);
    }

    private static double WordScore(string text)
    {
        int good = text.Count(char.IsLetterOrDigit);
        int noise = text.Length - good;
        double score = good < 2 ? -1 : good * (double)good / text.Length + 1;
        score -= noise;
        // Upside-down text often produces just as many characters, but
        // changes case or switches between letters and digits mid-word.
        if (good >= 3)
        {
            bool title = char.IsUpper(text[0]) && text.Skip(1).All(char.IsLower);
            if (title) score += 2;
            else if (text.All(char.IsLetter)) score += GoodCasing(text) ? 1 : 0;
            else if (text.Any(char.IsLetter) && text.Any(char.IsDigit)) score -= 1;
        }
        return score;
    }

    private sealed record Block(SD.Rectangle Bounds, SD.Rectangle[] Glyphs, int Size);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int Contrast(byte[] pixels, int p, Rgb bg)
    {
        ref byte pixel = ref pixels[4 * p];
        return Math.Max(Math.Abs(pixel - bg.Blue), Math.Max(Math.Abs(Unsafe.Add(ref pixel, 1) - bg.Green),
            Math.Abs(Unsafe.Add(ref pixel, 2) - bg.Red)));
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe int Contrast(byte* p, Rgb bg) =>
        Math.Max(Math.Abs(p[0] - bg.Blue), Math.Max(Math.Abs(p[1] - bg.Green), Math.Abs(p[2] - bg.Red)));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static unsafe bool Edge(byte* p, byte* q, int threshold) =>
        Math.Abs(p[0] - q[0]) >= threshold || Math.Abs(p[1] - q[1]) >= threshold ||
        Math.Abs(p[2] - q[2]) >= threshold;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static int ChangedPixels(Vector256<byte> a, Vector256<byte> b, byte tolerance)
    {
        var diff = Avx2.Or(Avx2.SubtractSaturate(a, b), Avx2.SubtractSaturate(b, a));
        var rgb = Avx2.And(diff, Vector256.Create(0x00ffffff).AsByte());
        var same = Avx2.CompareEqual(Avx2.SubtractSaturate(rgb, Vector256.Create(tolerance)).AsInt32(),
            Vector256<int>.Zero);
        return Avx.MoveMask(same.AsSingle()) ^ 255;
    }

    // A plain card or smooth gradient has no repeated sharp changes along either axis.
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe bool HasStrokes(BgraSnapshot source)
    {
        int width = source.Width, stride = width * 4;
        var columns = ArrayPool<byte>.Shared.Rent(width);
        try
        {
            Array.Clear(columns, 0, width);
            fixed (byte* start = source.Pixels)
            {
                byte* p = start;
                for (int y = 0; y < source.Height; y++)
                {
                    int row = 0;
                    int x = 0;
                    if (Avx2.IsSupported && width > 8)
                    {
                        if (y > 0 && Edge(p, p - stride, 6) && ++columns[0] >= 5) return true;
                        p += 4;
                        for (x = 1; x <= width - 8; x += 8, p += 32)
                        {
                            var current = Avx.LoadVector256(p);
                            row += BitOperations.PopCount((uint)ChangedPixels(current, Avx.LoadVector256(p - 4), 5));
                            if (row >= 5) return true;
                            if (y == 0) continue;
                            int bits = ChangedPixels(current, Avx.LoadVector256(p - stride), 5);
                            while (bits != 0)
                            {
                                if (++columns[x + BitOperations.TrailingZeroCount(bits)] >= 5) return true;
                                bits &= bits - 1;
                            }
                        }
                    }
                    for (; x < width; x++, p += 4)
                    {
                        if (x > 0 && Edge(p, p - 4, 6) && ++row >= 5) return true;
                        if (y > 0 && Edge(p, p - stride, 6) && ++columns[x] >= 5) return true;
                    }
                }
            }
            return false;
        }
        finally { ArrayPool<byte>.Shared.Return(columns); }
    }

    // Three-way partition discards all samples equal to the pivot in one
    // step. Most background tiles have a large majority of identical pixels.
    private static unsafe byte Median25(byte* values)
    {
        int low = 0, high = 24;
        while (low < high)
        {
            byte pivot = values[12];
            int less = low, greater = high, i = low;
            while (i <= greater)
            {
                byte v = values[i];
                if (v < pivot)
                {
                    values[i++] = values[less];
                    values[less++] = v;
                }
                else if (v > pivot)
                {
                    values[i] = values[greater];
                    values[greater--] = v;
                }
                else i++;
            }
            if (less > 12) high = less - 1;
            else if (greater < 12) low = greater + 1;
            else return pivot;
        }
        return values[12];
    }

    private static unsafe BgraSnapshot LocalContrast(BgraSnapshot source)
    {
        const int tile = 24;
        int w = source.Width, h = source.Height;
        var result = source.CreateCompatible();
        var pixels = result.Pixels;
        int rows = (h + tile - 1) / tile;
        if (w * h >= 128000) Parallel.For(0, rows, ProcessRow);
        else for (int row = 0; row < rows; row++) ProcessRow(row);
        return result;

        [MethodImpl(MethodImplOptions.AggressiveOptimization)]
        void ProcessRow(int row)
        {
            int top = row * tile, bottom = Math.Min(h, top + tile);
            byte* samples = stackalloc byte[75];
            fixed (byte* input = source.Pixels, output = pixels)
            for (int left = 0; left < w; left += tile)
            {
                int right = Math.Min(w, left + tile), n = 0;
                for (int y = 1; y < 10; y += 2)
                for (int x = 1; x < 10; x += 2)
                {
                    int index = (top + (bottom - top) * y / 10) * w + left + (right - left) * x / 10;
                    byte* sample = input + 4 * index;
                    samples[n] = sample[0];
                    samples[n + 25] = sample[1];
                    samples[n + 50] = sample[2];
                    n++;
                }
                var bg = new Rgb(Median25(samples + 50), Median25(samples + 25), Median25(samples));
                for (int y = top; y < bottom; y++)
                for (int x = left; x < right; x++)
                {
                    int index = y * w + x;
                    int diff = Contrast(input + index * 4, bg);
                    uint value = (uint)Math.Clamp(279 - diff * 2, 0, 255);
                    ((uint*)output)[index] = 0xff000000u | value * 0x010101u;
                }
            }
        }
    }

    // Expand one bit per BGRA pixel to a byte mask for the component walk.
    private static readonly ulong[] InkBytes = Enumerable.Range(0, 256).Select(bits =>
    {
        ulong mask = 0;
        for (int i = 0; i < 8; i++) mask |= (ulong)((bits >> i) & 1) << (i * 8);
        return mask;
    }).ToArray();

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe int MarkInk(byte[] pixels, Rgb bg, byte[] ink, int length, out bool blank)
    {
        int count = 0, i = 0;
        blank = true;
        fixed (byte* src = pixels, dst = ink)
        {
            if (Avx2.IsSupported)
            {
                var background = Vector256.Create(bg.Blue | bg.Green << 8 | bg.Red << 16).AsByte();
                var rgb = Vector256.Create(0x00ffffff).AsByte();
                var any = Vector256<byte>.Zero;
                for (; i <= length - 8; i += 8)
                {
                    var p = Avx.LoadVector256(src + i * 4);
                    var diff = Avx2.And(rgb, Avx2.Or(Avx2.SubtractSaturate(p, background),
                        Avx2.SubtractSaturate(background, p)));
                    any = Avx2.Or(any, diff);
                    var below = Avx2.CompareEqual(Avx2.SubtractSaturate(diff, Vector256.Create((byte)29)).AsInt32(),
                        Vector256<int>.Zero);
                    int bits = Avx.MoveMask(below.AsSingle()) ^ 255;
                    count += BitOperations.PopCount((uint)bits);
                    Unsafe.WriteUnaligned(dst + i, InkBytes[bits]);
                }
                blank = any == Vector256<byte>.Zero;
            }
            for (; i < length; i++)
            {
                int diff = Contrast(src + i * 4, bg);
                if (diff > 0) blank = false;
                count += dst[i] = (byte)(diff >= 30 ? 1 : 0);
            }
        }
        return count;
    }

    private static List<Block> FindBlocks(BgraSnapshot source, Rgb bg, out bool blank, out bool isolated, out bool shaded) =>
        DetectBlocks(source, bg, out blank, out isolated, out shaded, out _);

    private static List<Block> DetectBlocks(BgraSnapshot source, Rgb bg, out bool blank, out bool isolated,
        out bool shaded, out bool complete)
    {
        complete = false;
        isolated = false;
        int width = source.Width, height = source.Height, length = checked(width * height);
        var ink = ArrayPool<byte>.Shared.Rent(length);
        SD.Point[]? stack = null;
        var pieces = new List<SD.Rectangle>();
        try
        {
            int count = MarkInk(source.Pixels, bg, ink, length, out blank);
            shaded = count > length * .45;
            if (count == 0 || shaded) return [];

            // Flood whole horizontal runs. Adjacent rows extend one pixel
            // past either end to preserve eight-connected diagonal strokes.
            stack = ArrayPool<SD.Point>.Shared.Rent(Math.Min(count, 256));
            int cursor = 0;
            while (cursor < length)
            {
                int delta = ink.AsSpan(cursor, length - cursor).IndexOf((byte)1);
                if (delta < 0) break;
                cursor += delta;
                int y0 = Math.DivRem(cursor, width, out int x0);
                int left = x0, right = x0, top = y0, bottom = y0, area = 0;
                int pending = 1;
                stack[0] = new(x0, y0);
                while (pending > 0)
                {
                    var point = stack[--pending];
                    int y = point.Y, start = y * width;
                    if (ink[start + point.X] == 0) continue;
                    int a = point.X, b = a + 1;
                    while (a > 0 && ink[start + a - 1] != 0) a--;
                    while (b < width && ink[start + b] != 0) b++;
                    ink.AsSpan(start + a, b - a).Clear();
                    left = Math.Min(a, left);
                    right = Math.Max(b, right);
                    top = Math.Min(y, top);
                    bottom = Math.Max(y, bottom);
                    area += b - a;
                    for (int row = y - 1; row <= y + 1; row += 2)
                    {
                        if ((uint)row >= (uint)height) continue;
                        int offset = row * width, end = Math.Min(width - 1, b);
                        for (int x = Math.Max(0, a - 1); x <= end; x++)
                        {
                            if (ink[offset + x] == 0) continue;
                            if (pending == stack.Length)
                            {
                                var bigger = ArrayPool<SD.Point>.Shared.Rent(pending * 2);
                                stack.CopyTo(bigger, 0);
                                ArrayPool<SD.Point>.Shared.Return(stack);
                                stack = bigger;
                            }
                            stack[pending++] = new(x, row);
                            while (x < end && ink[offset + x + 1] != 0) x++;
                        }
                    }
                }
                var box = SD.Rectangle.FromLTRB(left, top, right, bottom + 1);
                if (area > length * .03 && area > box.Width * box.Height * .75 &&
                    box.Width > 30 && box.Height > 30)
                {
                    shaded = true;
                    continue;
                }
                if (area >= 4 && area >= box.Width * box.Height * .06 &&
                    Math.Max(box.Width, box.Height) <= 20 * Math.Min(box.Width, box.Height))
                    pieces.Add(box);
                if (pieces.Count > 8000) return [];
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(ink);
            if (stack != null) ArrayPool<SD.Point>.Shared.Return(stack);
        }
        var blocks = GroupPieces(pieces, out isolated);
        complete = blocks.Count is >= 2 and <= 8 && blocks.Sum(b => b.Glyphs.Length) == pieces.Count;
        return blocks;
    }

    private static List<Block> GroupPieces(List<SD.Rectangle> pieces, out bool isolated)
    {
        pieces.Sort((a, b) => a.Left.CompareTo(b.Left));
        int[] parent = Enumerable.Range(0, pieces.Count).ToArray();
        int Root(int i)
        {
            while (parent[i] != i) i = parent[i] = parent[parent[i]];
            return i;
        }
        static int Size(SD.Rectangle a) => Math.Max(a.Width, a.Height);
        for (int i = 0; i < pieces.Count; i++)
        {
            var a = pieces[i];
            for (int j = i + 1; j < pieces.Count && pieces[j].Left <= a.Right + Size(a) * 1.5; j++)
            {
                var b = pieces[j];
                double gap = Math.Min(Size(a), Size(b)) * .95 + 2;
                if (b.Left - a.Right > gap || b.Top - a.Bottom > gap || a.Top - b.Bottom > gap) continue;
                parent[Root(j)] = Root(i);
            }
        }

        var blocks = new List<Block>();
        foreach (var group in Enumerable.Range(0, pieces.Count).GroupBy(Root))
        {
            var glyphs = group.Select(i => pieces[i]).ToArray();
            var bounds = glyphs.Aggregate(SD.Rectangle.Union);
            // Touching letters can be one connected component. Only try a
            // single component as a tag when it is the entire selection.
            if (glyphs.Length == 1 && (pieces.Count > 1 || Math.Min(bounds.Width, bounds.Height) < 8 ||
                Size(bounds) > Math.Min(bounds.Width, bounds.Height) * 2.5)) continue;
            int size = glyphs.Select(Size).Order().ElementAt(glyphs.Length / 2);
            if (glyphs.Length == 2 && size < 6) continue;
            SplitCallouts(new(bounds, glyphs, size), blocks);
        }
        isolated = blocks.Count == 1 && blocks[0].Glyphs.Length == pieces.Count;
        return blocks.OrderByDescending(block => block.Glyphs.Length).ToList();
    }

    // A proximity group may contain two different baselines. Separate the
    // largest straight run and look again at the remaining centres. Do this
    // before OCR: a diagonal word's rectangular box can cover the other run.
    private static void SplitCallouts(Block block, List<Block> blocks)
    {
        var glyphs = block.Glyphs;
        if (glyphs.Length is >= 6 and <= 100)
        {
            var centers = glyphs.Select(Center).ToArray();
            // Keep OrderBy's stable tie breaks explicitly. Reuse the same
            // bounded scratch space for all 36 projections of this group.
            Span<(double Y, int Index)> rows = stackalloc (double, int)[glyphs.Length];
            Span<(double X, int Row)> along = stackalloc (double, int)[glyphs.Length];
            Span<int> run = stackalloc int[glyphs.Length];
            int runLength = 0;
            double bestSpan = double.MaxValue;
            for (int degrees = 0; degrees < 180; degrees += 5)
            {
                double radians = degrees * Math.PI / 180;
                double c = Math.Cos(radians), s = Math.Sin(radians);
                for (int i = 0; i < centers.Length; i++)
                    rows[i] = (centers[i].Y * c - centers[i].X * s, i);
                rows.Sort();
                int first = 0;
                for (int last = 0; last < rows.Length; last++)
                {
                    while (rows[last].Y - rows[first].Y > block.Size * .55) first++;
                    int count = last - first + 1;
                    double span = rows[last].Y - rows[first].Y;
                    if (count < runLength || (count == runLength && span >= bestSpan)) continue;
                    // Do not extend a diagonal across a large gap to pick up
                    // a couple of unrelated letters on its projected path.
                    var sorted = along[..count];
                    for (int i = 0; i < sorted.Length; i++)
                    {
                        var center = centers[rows[first + i].Index];
                        sorted[i] = (center.X * c + center.Y * s, first + i);
                    }
                    sorted.Sort();
                    int start = 0;
                    for (int end = 0; end < sorted.Length; end++)
                    {
                        var p = centers[rows[sorted[end].Row].Index];
                        if (end + 1 < sorted.Length)
                        {
                            var q = centers[rows[sorted[end + 1].Row].Index];
                            if ((q.X - p.X) * c + (q.Y - p.Y) * s <= 1.8 * block.Size) continue;
                        }
                        if (end - start + 1 >= runLength)
                        {
                            runLength = end - start + 1;
                            for (int i = 0; i < runLength; i++)
                                run[i] = rows[sorted[start + i].Row].Index;
                            bestSpan = span;
                        }
                        start = end + 1;
                    }
                }
            }
            if (runLength >= 3 && glyphs.Length - runLength >= 3)
            {
                var indices = run[..runLength].ToArray().ToHashSet();
                // Attach detached dots to the nearest stem.
                for (int i = 0; i < glyphs.Length; i++)
                {
                    if (Math.Max(glyphs[i].Width, glyphs[i].Height) >= block.Size * .45) continue;
                    var p = centers[i];
                    int stem = Enumerable.Range(0, glyphs.Length)
                        .Where(j => Math.Max(glyphs[j].Width, glyphs[j].Height) >= block.Size * .45)
                        .MinBy(j => Math.Pow(centers[j].X - p.X, 2) + Math.Pow(centers[j].Y - p.Y, 2));
                    if (indices.Contains(stem)) indices.Add(i);
                    else indices.Remove(i);
                }
                var line = glyphs.Where((_, i) => indices.Contains(i)).ToArray();
                var rest = glyphs.Where((_, i) => !indices.Contains(i)).ToArray();
                if (line.Length < 3 || rest.Length < 3)
                {
                    blocks.Add(block);
                    return;
                }
                var a = line.Aggregate(SD.Rectangle.Union);
                var b = rest.Aggregate(SD.Rectangle.Union);
                // Keep paragraphs together so the engine preserves line order.
                if (Math.Max(a.Width, a.Height) >= block.Size * 2 &&
                    Math.Max(b.Width, b.Height) >= block.Size * 2 &&
                    !Parallel(line, rest))
                {
                    blocks.Add(new(a, line, block.Size));
                    SplitCallouts(new(b, rest, block.Size), blocks);
                    return;
                }
            }
        }
        blocks.Add(block);

        static bool Parallel(SD.Rectangle[] a, SD.Rectangle[] b)
        {
            static double Heading(SD.Rectangle[] letters)
            {
                var centers = letters.Select(Center).ToArray();
                double x = centers.Average(p => p.X), y = centers.Average(p => p.Y);
                return .5 * Math.Atan2(2 * centers.Sum(p => (p.X - x) * (p.Y - y)),
                    centers.Sum(p => (p.X - x) * (p.X - x) - (p.Y - y) * (p.Y - y)));
            }
            return Math.Abs(Math.Sin(Heading(a) - Heading(b))) < .25;
        }
    }

    // A deskewed label concentrates ink into the fewest rows. Search
    // projections, not OCR passes, so off-grid angles cost the same as 45 degrees.
    private static readonly (float Cos, float Sin)[] Directions = Enumerable.Range(0, 180)
        .Select(d => ((float)Math.Cos(d * Math.PI / 180), (float)Math.Sin(d * Math.PI / 180))).ToArray();

    private static int FindAngle(Block block, BgraSnapshot source, Rgb bg) =>
        MeasureAngle(block, source, bg, null);

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe int MeasureAngle(Block block, BgraSnapshot source, Rgb bg, long[]? energy)
    {
        var box = block.Bounds;
        if (block.Glyphs.Length == 2)
        {
            var a = Center(block.Glyphs[0]);
            var b = Center(block.Glyphs[1]);
            return (180 + (int)Math.Round(Math.Atan2(b.Y - a.Y, b.X - a.X) * 4 / Math.PI) * 45) % 180;
        }
        int area = checked(box.Width * box.Height);
        int step = Math.Max(1, area / 30000);
        int capacity = (area + step - 1) / step;
        int offset = box.Width + box.Height;
        var points = ArrayPool<SD.Point>.Shared.Rent(capacity);
        var bins = ArrayPool<int>.Shared.Rent(2 * offset + 2);
        try
        {
            int count = 0, skip = 0;
            bool edges = block.Glyphs.Length == 0;
            var background = Vector256.Create(bg.Blue | bg.Green << 8 | bg.Red << 16).AsByte();
            fixed (byte* pixels = source.Pixels)
            for (int y = edges ? 1 : 0; y < box.Height; y++)
            {
                byte* row = pixels + ((box.Top + y) * source.Width + box.Left) * 4;
                int x = edges ? 1 : 0;
                if (Avx2.IsSupported)
                {
                    for (; x <= box.Width - 8; x += 8)
                    {
                        byte* p = row + x * 4;
                        var pixels8 = Avx.LoadVector256(p);
                        int bits = edges
                            ? ChangedPixels(pixels8, Avx.LoadVector256(p - 4), 9) |
                              ChangedPixels(pixels8, Avx.LoadVector256(p - source.Width * 4), 9)
                            : ChangedPixels(pixels8, background, 29);
                        while (bits != 0)
                        {
                            if (skip-- <= 0)
                            {
                                skip = step - 1;
                                points[count++] = new(x + BitOperations.TrailingZeroCount(bits), y);
                            }
                            bits &= bits - 1;
                        }
                    }
                }
                for (; x < box.Width; x++)
                {
                    byte* p = row + x * 4;
                    if (edges ? !Edge(p, p - 4, 10) && !Edge(p, p - source.Width * 4, 10)
                              : Contrast(p, bg) < 30) continue;
                    if (skip-- > 0) continue;
                    skip = step - 1;
                    points[count++] = new(x, y);
                }
            }

            if (count < 2) return 0;
            int best = ProjectionAngle(points, count, bins, offset, energy);
            if (block.Glyphs.Length == 1) return (int)Math.Round(best / 45.0) * 45 % 180;
            if (best <= 1 || best >= 179) return 0;
            return Math.Abs(best - 90) <= 1 ? 90 : best;
        }
        finally
        {
            ArrayPool<SD.Point>.Shared.Return(points);
            ArrayPool<int>.Shared.Return(bins);
        }
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static int ProjectionAngle(SD.Point[] points, int count, int[] bins, int offset, long[]? energy)
    {
        const int step = 5;
        Span<long> scores = stackalloc long[180];
        scores.Fill(-1);
        for (int d = 0; d < 180; d += step)
            scores[d] = Project(points, count, bins, offset, d);

        // Refine distinct local maxima on the circle, including neighbours
        // across 179/0. The coarse pass includes both 0 and 90 degrees.
        Span<int> peaks = stackalloc int[3] { -1, -1, -1 };
        for (int d = 0; d < 180; d += step)
        {
            long score = scores[d];
            if (score < scores[(d + 180 - step) % 180] || score < scores[(d + step) % 180]) continue;
            for (int i = 0; i < peaks.Length; i++)
            {
                if (peaks[i] >= 0 && scores[peaks[i]] >= score) continue;
                for (int j = peaks.Length - 1; j > i; j--) peaks[j] = peaks[j - 1];
                peaks[i] = d;
                break;
            }
        }
        foreach (int peak in peaks)
        {
            if (peak < 0) break;
            for (int delta = 1 - step; delta < step; delta++)
            {
                int d = (peak + delta + 180) % 180;
                if (scores[d] < 0) scores[d] = Project(points, count, bins, offset, d);
            }
        }
        if (energy != null) scores.CopyTo(energy);
        int best = 0;
        for (int d = 1; d < 180; d++)
            if (scores[d] > scores[best]) best = d;
        return best;
    }

    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private static unsafe long Project(SD.Point[] points, int count, int[] bins, int offset, int angle)
    {
        var (c, s) = Directions[angle];
        int length = 2 * offset + 2;
        Array.Clear(bins, 0, length);
        fixed (int* histogram = bins)
        fixed (SD.Point* samples = points)
        {
            float bias = offset + .5f;
            long score = 0;
            if (count < length)
            {
                for (int i = 0; i < count; i++)
                {
                    int row = (int)(samples[i].Y * c - samples[i].X * s + bias);
                    score += 2 * histogram[row]++ + histogram[row - 1] + histogram[row + 1];
                }
                return score;
            }
            for (int i = 0; i < count; i++)
                histogram[(int)(samples[i].Y * c - samples[i].X * s + bias)]++;

            // Count pairs in each bin and between adjacent bins once. This is
            // the incremental score without three dependent loads per sample.
            for (int i = 1; i < length; i++)
                score += (long)histogram[i] * (histogram[i] - 1 + histogram[i - 1]);
            return score;
        }
    }

    // Upright stacked capitals need translation, not rotation. Reflow an
    // evenly spaced column for the recognizer, retaining its original box.
    private static bool TryUnstack(Block block, BgraSnapshot source, Rgb background, out BgraSnapshot strip)
    {
        strip = null!;
        var letters = block.Glyphs.OrderBy(g => g.Top).ToArray();
        if (letters.Length < 3 || block.Bounds.Width > block.Size * 1.5) return false;
        int gap = Math.Max(1, block.Size / 8);
        int width = 0;
        for (int i = 0; i < letters.Length; i++)
        {
            var letter = letters[i];
            if (letter.Height < block.Size * .7 || letter.Height > block.Size * 1.4 ||
                (i > 0 && letter.Top < letters[i - 1].Bottom + gap)) return false;
            width += letter.Width + gap;
        }

        strip = Canvas(width, block.Size * 2, background);
        int x = 0;
        foreach (var letter in letters)
        {
            int y = (strip.Height - letter.Height) / 2;
            for (int row = 0; row < letter.Height; row++)
                Buffer.BlockCopy(source.Pixels, ((letter.Top + row) * source.Width + letter.Left) * 4,
                    strip.Pixels, ((y + row) * strip.Width + x) * 4, letter.Width * 4);
            x += letter.Width + gap;
        }
        return true;
    }
}
