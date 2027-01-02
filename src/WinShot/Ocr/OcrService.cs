using System.Buffers;
using System.Numerics;
using System.Diagnostics;
using System.Runtime.InteropServices;
using static WinShot.Core.NativeWinRt;
using WinShot.Core;
using SD = System.Drawing;
using SDI = System.Drawing.Imaging;

namespace WinShot.Ocr;

/// <summary>
/// Combined result of one recognition pass: OCR text plus any decoded QR
/// payloads found in the image. <paramref name="Lines"/> is the recognizer's raw output before
/// <see cref="OcrTextFormatter"/> joined or broke it, kept so the result toast can offer the
/// other answer after the user has seen the text -- joining is a preference you can only
/// judge once you are looking at it.
/// </summary>
public sealed record OcrCaptureResult(string Text, List<string> QrCodes, List<string> Lines)
{
    public OcrCaptureResult(string text, List<string> qrCodes)
        : this(text, qrCodes, new List<string>()) { }
}

/// <summary>
/// Extracts text from a bitmap using the built-in Windows OCR engine
/// (Windows.Media.Ocr) and decodes QR codes.
/// OCR requires an installed OCR-capable language pack.
/// </summary>
public static partial class OcrService
{
    private static readonly object EngineGate = new();
    private static OcrEngine? _engine;
    // Volatile because the unlocked fast path in GetEngine reads them: the engine is built
    // under EngineGate on whichever thread ran the capture, and the next capture can be on
    // another. Without this a stale read costs one more capture on the previous language.
    private static volatile bool _engineInitialized;
    private static volatile string _engineLanguage = AutoLanguage;

    /// <summary>The "let Windows decide" value of <see cref="PreferredLanguage"/>.</summary>
    public const string AutoLanguage = "auto";

    // Volatile, not guarded by EngineGate: GetEngine holds that lock across
    // OcrEngine.TryCreateFromLanguage, and this setter runs on the UI thread from Settings'
    // Changed event -- pressing Done while a capture built a cold engine stalled the UI for
    // the length of the build. Publishing the string is all the setter ever needed to do;
    // GetEngine re-reads it under the lock and rebuilds on the next capture.
    private static volatile string _preferredLanguage = AutoLanguage;

    /// <summary>
    /// BCP-47 tag the recognizer should prefer, or <see cref="AutoLanguage"/> to follow the
    /// user profile. App pushes Settings.OcrLanguage here at startup and whenever Settings is
    /// saved; changing it rebuilds the cached engine on the next capture rather than
    /// immediately, so a settings save never pays the engine-creation cost on the UI thread.
    /// </summary>
    public static string PreferredLanguage
    {
        get => _preferredLanguage;
        set
        {
            string tag = string.IsNullOrWhiteSpace(value) ? AutoLanguage : value.Trim();
            if (string.Equals(_preferredLanguage, tag, StringComparison.OrdinalIgnoreCase))
                return;
            _preferredLanguage = tag;
        }
    }

    /// <summary>
    /// The recognizer languages this machine actually has packs for, as BCP-47 tags with the
    /// display names Windows gives them. Empty when no pack is installed at all -- the combo
    /// then offers only "Automatically detect", which is the honest answer.
    /// </summary>
    public static IReadOnlyList<(string Tag, string Display)> AvailableLanguages()
    {
        try
        {
            return OcrEngine.AvailableRecognizerLanguages
                .Select(l => (l.LanguageTag, string.IsNullOrWhiteSpace(l.DisplayName) ? l.LanguageTag : l.DisplayName))
                .OrderBy(l => l.Item2, StringComparer.CurrentCultureIgnoreCase)
                .ToList();
        }
        catch (Exception ex)
        {
            Log.Error("Could not list OCR recognizer languages (non-fatal)", ex);
            return Array.Empty<(string, string)>();
        }
    }

    private const double MaxInitialUpscale = 4.0;
    private const int OcrTargetLongSide = 1600;

    /// <summary>Below this, an empty read might still be a glyph-size problem worth a
    /// second pass; at or above it, it is genuinely a picture with no text.</summary>
    private const int RetryLongSideFloor = 800;

    /// <summary>
    /// Builds the OCR engine ahead of the first capture. Creating it is a one-time cost
    /// that otherwise lands on whoever presses the hotkey first.
    /// </summary>
    public static void Warm() => _ = WarmAsync();

    internal static Task WarmAsync() => Task.Run(() =>
    {
        try
        {
            GetEngine();
        }
        catch (Exception ex)
        {
            Log.Error("OCR engine warm-up failed", ex);
        }
    });

    /// <summary>
    /// Runs barcode detection and OCR over <paramref name="bmp"/>.
    /// <paramref name="joinLines"/>=true joins OCR lines with spaces into a
    /// paragraph; false keeps one line per OCR line.
    /// Throws <see cref="OcrUnavailableException"/> when no OCR language pack
    /// is available and the image contains no barcodes either.
    /// </summary>
    public static Task<OcrCaptureResult> ExtractAsync(SD.Bitmap bmp, bool joinLines, bool detectQr = true) =>
        Task.Run(async () =>
        {
            var total = Stopwatch.StartNew();
            var engine = GetEngine();
            double fit = Math.Min(1.0, OcrEngine.MaxImageDimension / (double)Math.Max(bmp.Width, bmp.Height));
            using var snapshot = SnapshotAtScale(bmp, fit);
            long snapshotMs = total.ElapsedMilliseconds;

            var step = Stopwatch.StartNew();
            long deepBarcodeMs = 0;
            QrDetection? code = detectQr ? DetectQr(snapshot, out deepBarcodeMs) : null;
            long barcodeMs = step.ElapsedMilliseconds;
            step.Restart();
            List<Reading> detected = engine is null ? [] :
                await ReadDirectionsAsync(engine, snapshot, layout: false, code);
            long recognizeMs = step.ElapsedMilliseconds;
            if (code is { } detectedQr)
                detected = FilterLinesInsideQr(detected, [detectedQr.Bounds]);
            var lines = detected.Select(line => line.Text).ToList();
            string text = OcrTextFormatter.Format(lines, joinLines);

            LogOcrBreakdown(snapshot, snapshotMs, recognizeMs, barcodeMs, deepBarcodeMs, total.ElapsedMilliseconds);
            if (engine is null && code is null)
                throw new OcrUnavailableException(
                    "No OCR language pack is installed. Add one in Settings > Time & language.");
            return new OcrCaptureResult(text, code is { } hit ? [hit.Text] : [], lines);
        });

    internal static QrDetection? DetectQr(BgraSnapshot snapshot, out long deepMs)
    {
        deepMs = 0;
        try
        {
            var code = NativeQrDecoder.DecodeFast(snapshot, out bool scannedAllRows);
            if (code is not null) return code;

            var deepScan = Stopwatch.StartNew();
            try { return NativeQrDecoder.DecodeDeep(snapshot, skipGlobalScan: scannedAllRows); }
            finally { deepMs = deepScan.ElapsedMilliseconds; }
        }
        catch (Exception ex)
        {
            Log.Error("QR decode failed", ex);
            return null;
        }
    }

    /// <summary>
    /// Returns true when the center point of <paramref name="lineBounds"/> falls inside
    /// <paramref name="qrBounds"/> — used to strip garbled OCR lines read off a QR barcode.
    /// </summary>
    internal static bool IsLineCenterInsideQr(SD.Rectangle lineBounds, SD.Rectangle qrBounds)
    {
        if (lineBounds.Width <= 0 || lineBounds.Height <= 0 || qrBounds.Width <= 0 || qrBounds.Height <= 0)
            return false;
        int cx = lineBounds.X + (lineBounds.Width / 2);
        int cy = lineBounds.Y + (lineBounds.Height / 2);
        return qrBounds.Contains(cx, cy);
    }

    internal static List<T> FilterLinesInsideQrBoxes<T>(
        IEnumerable<T> lines,
        Func<T, SD.Rectangle> boundsSelector,
        IReadOnlyList<SD.Rectangle> qrBoxes)
    {
        if (qrBoxes.Count == 0)
            return lines as List<T> ?? lines.ToList();

        var kept = new List<T>();
        foreach (T item in lines)
        {
            SD.Rectangle bounds = boundsSelector(item);
            bool insideAny = false;
            for (int i = 0; i < qrBoxes.Count; i++)
            {
                if (IsLineCenterInsideQr(bounds, qrBoxes[i]))
                {
                    insideAny = true;
                    break;
                }
            }
            if (!insideAny)
                kept.Add(item);
        }
        return kept;
    }

    /// <summary>
    /// Whether an empty read is worth one more pass at a bigger scale, and at what scale.
    ///
    /// This loop used to double until it hit the engine's dimension cap. On a 218x224 crop
    /// with no text in it that was three passes ending on a 2528x2598 upscale — 6.4 seconds
    /// to answer "nothing here", which is the one answer that has to be quick. A retry only
    /// pays when the first pass was clamped by <see cref="InitialOcrScale"/>'s 4x ceiling
    /// and the result is still small enough that glyphs may sit under the engine's ~20px
    /// floor; past that the first pass has already seen everything a second one would.
    /// </summary>
    internal static bool ShouldRetryLarger(int width, int height, double scale, out double next)
    {
        next = 0;
        int maxSide = Math.Max(width, height);
        if (scale < MaxInitialUpscale - 0.01)
            return false; // the first pass already reached its target size
        if (maxSide * scale >= RetryLongSideFloor)
            return false; // already big enough that small glyphs were not the problem

        next = Math.Min(scale * 2, OcrEngine.MaxImageDimension / (double)maxSide);
        return next >= scale * 1.25;
    }

    /// <summary>Scale for the first OCR pass: small captures are magnified
    /// (up to 4x, toward a ~1600 px long side) so typical screen text clears
    /// the engine's minimum glyph size; oversized captures shrink to fit
    /// <see cref="OcrEngine.MaxImageDimension"/>.</summary>
    internal static double InitialOcrScale(int width, int height)
    {
        int maxSide = Math.Max(width, height);
        double upscale = Math.Clamp(OcrTargetLongSide / (double)maxSide, 1.0, MaxInitialUpscale);
        return Math.Min(upscale, OcrEngine.MaxImageDimension / (double)maxSide);
    }

    /// <summary>
    /// Where the words are, in <paramref name="bmp"/>'s OWN pixel coordinates. The engine
    /// reads a scaled copy, so every box is divided back down by the scale that was used —
    /// a caller that skipped that would redact the top-left quarter of the text.
    ///
    /// Returns an empty list when there is no language pack rather than throwing: the
    /// callers here are "hide the text if you can find it", not "read this out to me".
    /// </summary>
    public static async Task<IReadOnlyList<SD.Rectangle>> ExtractWordBoxesAsync(SD.Bitmap bmp)
    {
        OcrEngine? engine = GetEngine();
        if (engine is null) return Array.Empty<SD.Rectangle>();

        var words = await ReadWordsAsync(engine, bmp, layout: false);
        return words.Select(word => word.Box).ToArray();
    }

    internal static Task<SD.Rectangle[]> ConcealWordBoxesAsync(SD.Bitmap bmp) => Task.Run(async () =>
    {
        var engine = GetEngine() ?? throw new OcrUnavailableException("No OCR language pack is installed.");
        var bounds = new SD.Rectangle(0, 0, bmp.Width, bmp.Height);
        double scale = Math.Min(1d, OcrEngine.MaxImageDimension / (double)Math.Max(bmp.Width, bmp.Height));
        using var snapshot = SnapshotAtScale(bmp, scale);
        var (lines, _) = await engine.RecognizeAsync(snapshot).ConfigureAwait(false);
        double sx = bmp.Width / (double)snapshot.Width, sy = bmp.Height / (double)snapshot.Height;
        return lines.SelectMany(line => line.Words).Select(word =>
        {
            var r = word.BoundingRect;
            int pad = Math.Clamp((int)Math.Ceiling(.12 * r.Height * sy), 1, 4);
            var box = SD.Rectangle.FromLTRB((int)Math.Floor(r.Left * sx) - pad,
                (int)Math.Floor(r.Top * sy) - pad, (int)Math.Ceiling(r.Right * sx) + pad,
                (int)Math.Ceiling(r.Bottom * sy) + pad);
            return SD.Rectangle.Intersect(box, bounds);
        }).Where(r => r.Width > 0 && r.Height > 0).ToArray();
    });

    /// <summary>
    /// Every word the engine reads in <paramref name="bmp"/>, with its text, its box in the
    /// bitmap's OWN pixels and the line it sits on, in reading order. This is what the
    /// editor's Text select draws and picks from, the way Live Text on a Mac lets you drag
    /// across the words in a picture.
    ///
    /// Throws <see cref="OcrUnavailableException"/> when there is no language pack: unlike
    /// the redaction caller, the user asked to read this text, so "nothing found" would send
    /// them looking for a fault in the picture instead of the missing pack.
    /// </summary>
    public static async Task<IReadOnlyList<OcrTextWord>> ExtractWordLayoutAsync(SD.Bitmap bmp)
    {
        OcrEngine? engine = GetEngine();
        if (engine is null)
            throw new OcrUnavailableException(
                "No OCR language pack is installed. Add one in Settings > Time & language.");

        return await ReadWordsAsync(engine, bmp, layout: true);
    }

    private static Task<IReadOnlyList<OcrTextWord>> ReadWordsAsync(OcrEngine engine, SD.Bitmap bmp, bool layout) =>
        Task.Run<IReadOnlyList<OcrTextWord>>(async () =>
        {
            var image = new SD.Rectangle(0, 0, bmp.Width, bmp.Height);
            double fit = Math.Min(1, OcrEngine.MaxImageDimension / (double)Math.Max(image.Width, image.Height));
            using var snapshot = SnapshotAtScale(bmp, fit);
            var code = layout ? DetectQr(snapshot, out _) : null;
            var lines = await ReadDirectionsAsync(engine, snapshot, layout, code);
            if (code is { } qr)
                lines = FilterLinesInsideQr(lines, [qr.Bounds]);
            double sx = image.Width / (double)snapshot.Width, sy = image.Height / (double)snapshot.Height;
            return lines.SelectMany((line, i) => line.Words.Select(w => new OcrTextWord(w.Text,
                ScaleWordBox(w.Box.X * sx, w.Box.Y * sy, w.Box.Width * sx, w.Box.Height * sy, 1, image), i))).ToArray();
        });

    /// <summary>
    /// Scale for a whole-picture word read. A full screenshot's text is small, and the engine
    /// misses glyphs under ~20 px, so the picture is read as large as the engine allows, up to
    /// twice its size — a 1080p capture reads at 1.35x instead of 1x. Small pictures still get
    /// <see cref="InitialOcrScale"/>'s bigger lift.
    /// </summary>
    internal static double LayoutOcrScale(int width, int height)
    {
        int maxSide = Math.Max(1, Math.Max(width, height));
        double cap = OcrEngine.MaxImageDimension / (double)maxSide;
        double lift = Math.Max(InitialOcrScale(width, height), Math.Min(2.0, cap));
        return Math.Min(lift, cap);
    }

    /// <summary>
    /// One word box, divided back down by the scale the engine read at and clipped to the
    /// image. Rounding is deliberately outward — floor the origin, ceil the size — so the
    /// box never lands a pixel INSIDE a glyph, which for a redaction would leave a sliver
    /// of the letter showing.
    /// </summary>
    internal static SD.Rectangle ScaleWordBox(
        double x, double y, double width, double height, double scale, SD.Rectangle image)
    {
        if (scale <= 0 || !double.IsFinite(scale)) return SD.Rectangle.Empty;

        int left = (int)Math.Floor(x / scale);
        int top = (int)Math.Floor(y / scale);
        var box = new SD.Rectangle(
            left,
            top,
            (int)Math.Ceiling((x + width) / scale) - left,
            (int)Math.Ceiling((y + height) / scale) - top);
        box.Intersect(image);
        return box;
    }

    internal static BgraSnapshot SnapshotAtScale(SD.Bitmap bmp, double scale)
    {
        if (!(scale > 0 && scale <= 1)) throw new ArgumentOutOfRangeException(nameof(scale));
        return scale == 1 ? CaptureBgraSnapshot(bmp) : ReadSnapshot(bmp, scale);
    }

    private static void LogOcrBreakdown(
        BgraSnapshot snapshot,
        long snapshotMs,
        long recognizeMs,
        long barcodeMs,
        long deepBarcodeMs,
        long totalMs)
    {
        if (totalMs <= 50)
            return;

        Log.Info(
            "Perf ocr breakdown: " +
            $"snapshot={snapshotMs} " +
            $"recognize={recognizeMs} barcode={barcodeMs} " +
            $"deepBarcode={deepBarcodeMs} " +
            $"total={totalMs} ms size={snapshot.Width}x{snapshot.Height}");
    }

    /// <summary>
    /// Whether an OCR engine can be created at all. Callers that tolerate a missing language
    /// pack (word boxes come back empty) need this to tell "nothing to read here" apart from
    /// "this machine cannot read anything".
    /// </summary>
    public static bool HasLanguagePack() => GetEngine() is not null;

    private static OcrEngine? GetEngine()
    {
        if (_engineInitialized && string.Equals(_engineLanguage, _preferredLanguage, StringComparison.OrdinalIgnoreCase))
            return _engine;

        lock (EngineGate)
        {
            string wanted = _preferredLanguage;
            if (_engineInitialized && string.Equals(_engineLanguage, wanted, StringComparison.OrdinalIgnoreCase))
                return _engine;

            // An explicit choice is a preference, not a demand: a user who picks a language
            // and then uninstalls its pack must still get OCR rather than "no engine".
            OcrEngine? engine = null;
            if (!string.Equals(wanted, AutoLanguage, StringComparison.OrdinalIgnoreCase))
            {
                try { engine = OcrEngine.TryCreateFromLanguage(wanted); }
                catch (Exception ex) { Log.Error($"OCR language '{wanted}' is not available; falling back", ex); }
            }

            _engine = engine
                ?? OcrEngine.TryCreateFromUserProfileLanguages()
                ?? OcrEngine.TryCreateFromLanguage("en-US");
            _engineLanguage = wanted;
            _engineInitialized = true; // last: the fast path gates on it, so _engine and
                                       // _engineLanguage must both be published first

            return _engine;
        }
    }

    private static BgraSnapshot CaptureBgraSnapshot(SD.Bitmap bmp) => ReadSnapshot(bmp, 1);

    private static BgraSnapshot ReadSnapshot(SD.Bitmap bmp, double scale)
    {
        lock (bmp)
        {
            var rect = new SD.Rectangle(0, 0, bmp.Width, bmp.Height);
            int w = Math.Max(1, (int)Math.Round(rect.Width * scale));
            int h = Math.Max(1, (int)Math.Round(rect.Height * scale));
            var format = bmp.PixelFormat switch
            {
                SDI.PixelFormat.Format24bppRgb when scale < 1 => SDI.PixelFormat.Format24bppRgb,
                SDI.PixelFormat.Format32bppRgb => SDI.PixelFormat.Format32bppRgb,
                SDI.PixelFormat.Format32bppPArgb => SDI.PixelFormat.Format32bppPArgb,
                _ => SDI.PixelFormat.Format32bppArgb // LockBits converts indexed and 24-bit inputs.
            };
            var kind = format switch
            {
                SDI.PixelFormat.Format24bppRgb or SDI.PixelFormat.Format32bppRgb => AlphaKind.Ignored,
                SDI.PixelFormat.Format32bppPArgb => AlphaKind.Premultiplied,
                _ => AlphaKind.Straight,
            };
            var result = BgraSnapshot.Rent(w, h);
            try
            {
                var data = bmp.LockBits(rect, SDI.ImageLockMode.ReadOnly, format);
                try
                {
                    if (scale < 1)
                        Downsample(data, result, kind, format == SDI.PixelFormat.Format24bppRgb ? 3 : 4);
                    else if (data.Stride == w * 4)
                        Marshal.Copy(data.Scan0, result.Pixels, 0, result.Bytes.Length);
                    else
                        for (int y = 0; y < h; y++)
                            Marshal.Copy(data.Scan0 + y * data.Stride, result.Pixels, y * w * 4, w * 4);
                }
                finally { bmp.UnlockBits(data); }
                if (scale == 1) MakeOpaque(result.Bytes, kind);
                return result;
            }
            catch
            {
                result.Dispose();
                throw;
            }
        }
    }

    // Integrate each destination pixel's source area. Unlike point sampling,
    // even a one-pixel stroke contributes when the reduction exceeds 2:1.
    private static unsafe void Downsample(SDI.BitmapData data, BgraSnapshot target, AlphaKind kind, int pixelBytes)
    {
        int width = target.Width, height = target.Height;
        double dx = data.Width / (double)width, dy = data.Height / (double)height;
        var columns = new (int Left, int Right, float First, float Last)[width];
        for (int x = 0; x < width; x++)
        {
            double start = x * dx, end = (x + 1) * dx;
            int left = (int)start, right = Math.Min(data.Width, (int)Math.Ceiling(end)) - 1;
            columns[x] = (left, right, (float)(left + 1 - start), (float)(end - right));
        }
        float factor = (float)(1 / (dx * dy));
        Parallel.For(0, height, y =>
        {
            double start = y * dy, end = (y + 1) * dy;
            int top = (int)start, bottom = Math.Min(data.Height, (int)Math.Ceiling(end)) - 1;
            for (int x = 0; x < width; x++)
            {
                var (left, right, first, last) = columns[x];
                Vector4 sum = default;
                for (int row = top; row <= bottom; row++)
                {
                    byte* p = (byte*)data.Scan0 + (long)row * data.Stride;
                    Vector4 line = default;
                    byte* pixel = p + left * pixelBytes;
                    for (int i = left; i <= right; i++, pixel += pixelBytes)
                    {
                        var rgb = new Vector4(pixel[0], pixel[1], pixel[2], 0);
                        if (kind != AlphaKind.Ignored && pixel[3] != 255)
                        {
                            if (kind == AlphaKind.Straight) rgb *= pixel[3] / 255f;
                            rgb += new Vector4(255 - pixel[3]);
                        }
                        line += rgb * (i == left ? first : i == right ? last : 1);
                    }
                    sum += line * (float)(row == top ? top + 1 - start : row == bottom ? end - bottom : 1);
                }
                var color = Vector4.Min(sum * factor + new Vector4(.5f), new Vector4(255));
                int offset = (y * width + x) * 4;
                target.Pixels[offset] = (byte)color.X;
                target.Pixels[offset + 1] = (byte)color.Y;
                target.Pixels[offset + 2] = (byte)color.Z;
                target.Pixels[offset + 3] = 255;
            }
        });
    }

    internal static uint MaxImageDimension => OcrEngine.MaxImageDimension;

    private sealed class OcrEngine(ComPtr engine)
    {
        private static ComPtr Statics() => Factory("Windows.Media.Ocr.OcrEngine", "5BFFA85A-3384-3540-9940-699120D428A8");
        private static readonly Lazy<uint> Limit = new(() =>
        {
            using var factory = Statics();
            return factory.Get<uint>(6);
        });
        internal static uint MaxImageDimension => Limit.Value;

        internal static IEnumerable<(string LanguageTag, string DisplayName)> AvailableRecognizerLanguages
        {
            get
            {
                using var factory = Statics();
                using var languages = factory.Object(7);
                int count = languages.Get<int>(7);
                for (int i = 0; i < count; i++)
                {
                    using var language = languages.Indexed(6, i);
                    yield return (language.Text(6), language.Text(7));
                }
            }
        }

        internal static OcrEngine? TryCreateFromUserProfileLanguages()
        {
            using var factory = Statics();
            var value = factory.Object(10);
            return value.Ptr == 0 ? null : new(value);
        }

        internal static OcrEngine? TryCreateFromLanguage(string tag)
        {
            using var languages = Factory("Windows.Globalization.Language", "9B0252AC-0C27-44F8-B792-9793FB66C63E");
            using var name = new HString(tag);
            using var language = languages.Object(6, name.Value);
            using var factory = Statics();
            var value = factory.Object(9, language.Ptr);
            return value.Ptr == 0 ? null : new(value);
        }

        internal readonly record struct Word(string Text, SD.RectangleF BoundingRect);
        internal readonly record struct Line(string Text, Word[] Words);

        // A completion callback avoids rounding every fast OCR pass up to the
        // Windows timer resolution. Never resume recognition on the COM callback.
        [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
        private sealed class Completion : IOcrOperationCompleted
        {
            internal readonly TaskCompletionSource Ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
            public int Invoke(nint operation, int status)
            {
                Ready.TrySetResult();
                return 0;
            }
        }

        // A second RecognizeAsync on the same Windows engine cancels the
        // previous one. Allow resampling to overlap, but queue recognition.
        private readonly SemaphoreSlim _recognition = new(1, 1);

        internal async Task<(Line[] Lines, double? TextAngle)> RecognizeAsync(BgraSnapshot snapshot)
        {
            var bitmap = ToSoftwareBitmap(snapshot);
            await _recognition.WaitAsync().ConfigureAwait(false);
            try
            {
                using var operation = engine.Object(6, bitmap.Ptr);
                var completion = new Completion();
                operation.SetHandler<IOcrOperationCompleted>(6, completion);
                await completion.Ready.Task.ConfigureAwait(false);
                using var result = operation.Object(8);
                using var angle = result.Object(7);
                using var lines = result.Object(6);
                var output = new Line[lines.Get<int>(7)];
                for (int i = 0; i < output.Length; i++)
                {
                    using var line = lines.Indexed(6, i);
                    using var words = line.Object(6);
                    var items = new Word[words.Get<int>(7)];
                    for (int j = 0; j < items.Length; j++)
                    {
                        using var word = words.Indexed(6, j);
                        items[j] = new(word.Text(7), word.Get<SD.RectangleF>(6));
                    }
                    output[i] = new(line.Text(7), items);
                }
                return (output, angle.Ptr == 0 ? null : angle.Get<double>(6));
            }
            finally
            {
                _recognition.Release();
                bitmap.Close();
            }
        }
    }

    private static ComPtr ToSoftwareBitmap(BgraSnapshot snapshot) =>
        CreateBgraBitmap(snapshot.Bytes, snapshot.Width, snapshot.Height);

    // A rented array may contain a tail from a different capture. Only Bytes
    // belongs to this image. Callers supplying their own pixels retain ownership.
    internal sealed class BgraSnapshot(byte[] pixels, int width, int height) : IDisposable
    {
        public byte[] Pixels { get; } = pixels;
        public int Width { get; } = width;
        public int Height { get; private set; } = height;
        internal Span<byte> Bytes => Pixels.AsSpan(0, checked(Width * Height * 4));
        private bool _pooled;

        internal static BgraSnapshot Rent(int width, int height) =>
            new(ArrayPool<byte>.Shared.Rent(checked(width * height * 4)), width, height) { _pooled = true };

        // Owned scratch follows the source lifetime convention. An external
        // snapshot gets an independent exact-length array without a pool lease.
        internal BgraSnapshot CreateCompatible() => _pooled ? Rent(Width, Height) :
            new(GC.AllocateUninitializedArray<byte>(Bytes.Length), Width, Height);

        internal void TrimRows(int trim)
        {
            Height -= 2 * trim;
            Pixels.AsSpan(trim * Width * 4, Bytes.Length).CopyTo(Bytes);
        }

        public void Dispose()
        {
            if (!_pooled) return;
            _pooled = false;
            ArrayPool<byte>.Shared.Return(Pixels);
        }
    }

    internal enum AlphaKind { Ignored, Straight, Premultiplied }

    /// <summary>
    /// Composite see-through pixels over white. Ignore the undefined alpha
    /// byte in BitBlt RGB captures and keep all working pixels opaque.
    /// </summary>
    internal static void MakeOpaque(Span<byte> bgra, AlphaKind kind)
    {
        int i = 0;
        var alpha = new Vector<uint>(0xff000000);
        if (Vector.IsHardwareAccelerated)
        {
            var pixels = MemoryMarshal.Cast<byte, uint>(bgra);
            int p = 0;
            for (; p <= pixels.Length - Vector<uint>.Count; p += Vector<uint>.Count)
            {
                var batch = new Vector<uint>(pixels[p..]);
                if (kind == AlphaKind.Ignored) (batch | alpha).CopyTo(pixels[p..]);
                else if ((batch & alpha) != alpha) break;
            }
            i = p * 4;
        }
        for (; i + 3 < bgra.Length; i += 4)
        {
            int a = bgra[i + 3];
            if (kind == AlphaKind.Ignored || a == 255) { bgra[i + 3] = 255; continue; }
            int white = 255 - a;
            for (int c = 0; c < 3; c++)
            {
                int v = kind == AlphaKind.Premultiplied
                    ? bgra[i + c] + white
                    : (bgra[i + c] * a + 255 * white + 127) / 255;
                bgra[i + c] = (byte)Math.Min(255, v);
            }
            bgra[i + 3] = 255;
        }
    }

    /// <summary>
    /// The average colour around the image's edge, which is its background in nearly every
    /// selection of screen text.
    /// </summary>
    internal static (byte B, byte G, byte R) EdgeColour(byte[] bgra, int width, int height)
    {
        long b = 0, g = 0, r = 0, n = 0;
        void Add(int x, int y)
        {
            int i = (y * width + x) * 4;
            b += bgra[i]; g += bgra[i + 1]; r += bgra[i + 2]; n++;
        }
        for (int x = 0; x < width; x++) { Add(x, 0); Add(x, height - 1); }
        for (int y = 1; y < height - 1; y++) { Add(0, y); Add(width - 1, y); }
        if (n == 0) return (255, 255, 255);
        return ((byte)(b / n), (byte)(g / n), (byte)(r / n));
    }

    /// <summary>
    /// The image with a margin of its own background colour on every side. Windows OCR
    /// regularly drops a word that touches the edge of a tight selection; a margin gives
    /// every glyph room on all sides.
    /// </summary>
    internal static byte[] Pad(byte[] bgra, int width, int height, int pad, out int newWidth, out int newHeight)
    {
        var (eb, eg, er) = EdgeColour(bgra, width, height);
        newWidth = width + pad * 2;
        newHeight = height + pad * 2;
        var output = new byte[newWidth * newHeight * 4];
        for (int i = 0; i < output.Length; i += 4)
        {
            output[i] = eb; output[i + 1] = eg; output[i + 2] = er; output[i + 3] = 255;
        }
        for (int y = 0; y < height; y++)
            Buffer.BlockCopy(bgra, y * width * 4, output, ((y + pad) * newWidth + pad) * 4, width * 4);
        return output;
    }

    /// <summary>
    /// A second look for an image the plain pass read nothing from: grey, stretched to full
    /// contrast, and turned to dark text on a light ground when the background is dark
    /// (light text on a dark theme is the case the engine misses most).
    /// </summary>
    internal static byte[] Enhance(byte[] bgra, int width, int height)
    {
        var output = new byte[checked(width * height * 4)];
        EnhanceInto(bgra, width, height, output);
        return output;
    }

    private static void EnhanceInto(byte[] bgra, int width, int height, byte[] output)
    {
        var (eb, eg, er) = EdgeColour(bgra, width, height);
        bool darkGround = (er * 299 + eg * 587 + eb * 114) / 1000 < 128;
        var scratch = ArrayPool<byte>.Shared.Rent(width * height);
        try
        {
            EnhancePixels(bgra, output, scratch.AsSpan(0, width * height), new Rgb(er, eg, eb), darkGround);
        }
        finally { ArrayPool<byte>.Shared.Return(scratch); }
    }

    private static void EnhancePixels(byte[] bgra, byte[] output, Span<byte> grey, Rgb background, bool darkGround)
    {
        int lo = 255, hi = 0;
        for (int p = 0, i = 0; p < grey.Length; p++, i += 4)
        {
            int v = (bgra[i + 2] * 299 + bgra[i + 1] * 587 + bgra[i] * 114) / 1000;
            if (darkGround) v = 255 - v;
            grey[p] = (byte)v;
            if (v < lo) lo = v;
            if (v > hi) hi = v;
        }
        // Equally bright foreground and background can still be far apart in RGB.
        if (hi - lo < 30)
        {
            int peak = 0;
            for (int p = 0; p < grey.Length; p++)
                peak = Math.Max(peak, Contrast(bgra, p, background));
            if (peak > (hi - lo) * 2)
            {
                lo = 255 - peak;
                hi = 255;
                for (int p = 0; p < grey.Length; p++)
                    grey[p] = (byte)(255 - Contrast(bgra, p, background));
            }
        }
        int span = Math.Max(1, hi - lo);
        for (int p = 0, i = 0; p < grey.Length; p++, i += 4)
        {
            byte v = (byte)Math.Clamp((grey[p] - lo) * 255 / span, 0, 255);
            output[i] = v; output[i + 1] = v; output[i + 2] = v; output[i + 3] = 255;
        }
    }

    /// <summary>The margin, in OCR pixels, put around a pass: about one tall glyph.</summary>
    internal static int OcrPad(int width, int height, double scale)
    {
        int pad = (int)Math.Round(Math.Clamp(0.04 * Math.Max(width, height) * scale, 16, 48));
        // Never push the padded image past the engine's dimension cap.
        int room = (int)((OcrEngine.MaxImageDimension - Math.Max(width, height) * scale) / 2);
        return Math.Max(0, Math.Min(pad, room));
    }
}

/// <summary>
/// The one OCR failure whose message is written for the user rather than the log, so the
/// one the caller is allowed to put on screen verbatim. It is a type and not a message on
/// <see cref="InvalidOperationException"/> because catching the base type caught every
/// framework InvalidOperationException the SoftwareBitmap and GDI+ work inside
/// <see cref="OcrService.ExtractAsync"/> can raise, and quoted those to the user too.
/// </summary>
public sealed class OcrUnavailableException(string message) : Exception(message);

/// <summary>One recognised word: its text, its box in the read bitmap's pixels, and its line (0-based, reading order).</summary>
public sealed record OcrTextWord(string Text, SD.Rectangle Box, int Line);

[System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
[ComVisible(true), Guid("989C1371-444A-5E7E-B197-9EAAF9D2829A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IOcrOperationCompleted
{
    [PreserveSig] int Invoke(nint operation, int status);
}
