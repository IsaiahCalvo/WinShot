using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>Persistent guidance shown in the controls bar during a scrolling capture.</summary>
public enum ScrollHint
{
    None,
    /// <summary>Frames stopped aligning (scrolled too fast / blank gap). Scrolling back up
    /// over captured content re-locks the capture and appending resumes.</summary>
    SlowDown,
    /// <summary>The live frame sits entirely over already-captured content (user scrolled
    /// back up). Nothing is appended until they scroll past the capture's end again.</summary>
    AlreadyCaptured,

    /// <summary>Auto-Scroll is on but the pointer has left the region, so nothing is being
    /// injected. Moving the pointer back over the region resumes immediately.</summary>
    MoveCursorHere,
}

/// <summary>Whether Auto-Scroll may inject a wheel step right now. Auto-Scroll drives the
/// page under the pointer, so it only runs while the pointer is over the captured region:
/// parking the pointer elsewhere is how the user pauses, and it is what makes the wheel
/// reach the right window without the loop moving anyone's cursor.</summary>
internal static class ScrollAutoScrollGate
{
    /// <param name="cursorRouted">Whether the input method in use routes by pointer position.
    /// Only the injected wheel does; a wheel message and a page key are posted to a window
    /// handle and work with the pointer anywhere, so gating those would stall a run -- and
    /// tell the user to move a pointer that has nothing to do with it -- for no reason.</param>
    public static bool MayInject(bool cursorRouted, SD.Rectangle region, SD.Point cursor) =>
        !cursorRouted || region.Contains(cursor);
}

/// <summary>Hard limits that keep an in-memory scroll capture within a predictable budget.</summary>
internal static class ScrollingCaptureLimits
{
    public const int AbsoluteMaxLength = 32000;
    public const long MaxCanvasBytes = 512L * 1024 * 1024;
    private const int BytesPerPixel = 4;

    public static int MaxLengthForCrossAxis(int crossAxisPixels)
    {
        if (crossAxisPixels <= 0) return 0;
        long memoryLimited = MaxCanvasBytes / (BytesPerPixel * (long)crossAxisPixels);
        return (int)Math.Clamp(memoryLimited, 1, AbsoluteMaxLength);
    }

    public static bool IsRegionSafe(SD.Rectangle region)
        => region.Width > 0 && region.Height > 0 &&
           (long)region.Width * region.Height * BytesPerPixel <= MaxCanvasBytes;
}

/// <summary>
/// Repeatedly captures a fixed screen region and stitches the frames into one tall image
/// (or one wide image for <see cref="ScrollDirection.Horizontal"/>). The user scrolls the
/// content themselves; when <paramref name="autoScroll"/> reads true the service also injects
/// wheel input (only while the cursor is inside the region, mirroring CleanShot's Auto-Scroll).
/// Rust tracks displacement and renders the final image. The managed matcher supplies
/// independent seam confidence, incremental previews and a recovery canvas.
/// When alignment is lost, the frame is re-located against the WHOLE stitched canvas — so
/// scrolling back up re-syncs the capture instead of silently dropping the span, and scrolling
/// over already-captured content never duplicates rows. Sticky footers are detected and
/// excluded from every seam, then re-attached once at the end.
/// The loop runs on the thread pool; all callbacks fire on thread-pool threads.
/// </summary>
public static class ScrollingCaptureService
{
    private const int VeryLargeThreshold = 24000;

    // Budget a whole frame, including capture and matching, rather than
    // sleeping an additional frame after an expensive grab.
    private const int ActivePollMs = 14;
    private const int ManualPollMs = 45;
    private const int IdleThreshold = 5;

    // Only unchanged pages pay the old minimum wait. A late first paint still
    // has until the original maximum (350 + 3 * 120 ms) to finish moving.
    private const int AutoPollMs = 20;
    internal const int NoMovementMs = 470;
    internal const int SettleTimeoutMs = 710;

    /// <summary>Auto mode: consecutive identical frames after a scroll = end of content.
    /// 3 (not 2) so a lazy-loading page gets ~2 extra seconds to produce new content.</summary>
    private const int EndOfContentStreak = 3;

    private const int WheelDelta = 120;
    private const int ManualTimeoutMs = 10 * 60 * 1000;
    private const int PreviewThrottleMs = 150;

    /// <summary>
    /// Runs a scrolling capture over <paramref name="screenRegion"/> (physical screen
    /// coordinates). <paramref name="presetDirection"/> null = auto-detect from the first
    /// aligned movement. Returns the stitched bitmap, or null when cancelled (Esc) or when
    /// nothing was captured. Cancelling <paramref name="ct"/> finalizes with the result so
    /// far (the Done button); Esc discards.
    /// </summary>
    public static Task<SD.Bitmap?> RunAsync(SD.Rectangle screenRegion,
        ScrollDirection? presetDirection, Func<bool> autoScroll, Action<string> status,
        Action<ScrollHint> hint, CancellationToken ct, Action<SD.Bitmap>? preview = null,
        Func<SD.Rectangle, SD.Bitmap>? frameSource = null, bool paneScoped = false,
        Func<SD.Point>? cursorSource = null, Action<int, bool>? scrollInput = null,
        bool reverse = false) =>
        RunControlledAsync(screenRegion, presetDirection, autoScroll, status, hint, ct, new(),
            preview, frameSource, paneScoped, cursorSource, scrollInput, reverse);

    internal sealed class Controls
    {
        internal volatile ScrollHeading Requested;
        internal volatile ScrollHeading Detected;
        internal volatile bool Paused;
        internal volatile int MaxNotches = 8;
        internal Action<int>? AdvanceTime { get; init; }
        internal Func<long>? Clock { get; init; }
        internal readonly List<SeamMatch> Seams = new();
    }

    internal static async Task<SD.Bitmap?> RunControlledAsync(SD.Rectangle screenRegion,
        ScrollDirection? presetDirection, Func<bool> autoScroll, Action<string> status,
        Action<ScrollHint> hint, CancellationToken ct, Controls controls, Action<SD.Bitmap>? preview = null,
        Func<SD.Rectangle, SD.Bitmap>? frameSource = null, bool paneScoped = false,
        Func<SD.Point>? cursorSource = null, Action<int, bool>? scrollInput = null,
        bool reverse = false)
    {
        if (screenRegion.Width < 1 || screenRegion.Height < 1)
            return null;
        if (!ScrollingCaptureLimits.IsRegionSafe(screenRegion))
        {
            status("Selected region is too large to capture safely.");
            return null;
        }

        return await Task.Run(() =>
        {
            try
            {
                using var loop = new Loop(screenRegion, presetDirection, autoScroll, status, hint, preview, ct, frameSource, paneScoped, cursorSource, scrollInput, reverse, controls);
                return loop.Run();
            }
            catch (Exception ex)
            {
                Log.Error("Scrolling capture failed mid-run", ex);
                return null;
            }
        }, CancellationToken.None).ConfigureAwait(false);
    }

    // The caller owns the pre-scroll frame. Transfer just the settled sample
    // back to it and release every intermediate frame, even on cancellation.
    internal static SD.Bitmap? PollAfterScroll(SD.Bitmap before, Func<SD.Bitmap> grab,
        Func<int, bool> wait, Func<long> milliseconds)
    {
        long start = milliseconds();
        SD.Bitmap? previous = null;
        bool changed = false;
        int localChanges = 0;
        try
        {
            while (milliseconds() - start < SettleTimeoutMs && wait(AutoPollMs))
            {
                var current = grab();
                using var prior = previous;
                previous = current;
                // Vectorized equality stops at the first difference and catches
                // small changes that a sparse hash of the viewport could miss.
                if (!ImageStitcher.FramesIdentical(prior ?? before, current))
                {
                    changed = true;
                    if (prior is null || !ViewportContent.LocalChange(prior, current))
                    {
                        localChanges = 0;
                        continue;
                    }
                    if (++localChanges < 3) continue;
                }
                if (milliseconds() - start < NoMovementMs &&
                    (!changed || ImageStitcher.FramesIdentical(before, current) ||
                     ViewportContent.LocalChange(before, current)))
                    continue;

                previous = null;
                return current;
            }
            return null;
        }
        finally { previous?.Dispose(); }
    }

    // =====================================================================
    //  Capture loop
    // =====================================================================

    private sealed class Loop : IDisposable
    {
        private readonly SD.Rectangle _region;
        private readonly Func<bool> _autoScroll;
        private readonly Action<string> _status;
        private readonly Action<ScrollHint> _hint;
        private readonly Action<SD.Bitmap>? _preview;
        private readonly CancellationToken _ct;
        /// <summary>The region was already narrowed to the scrolling pane by the wheel
        /// probe — the sidebar band/compositor heuristics must stay OFF: inside a real
        /// pane they misread wide blank margins and rails as "sidebars" and paint over
        /// content (observed live 2026-08-05: left=64/right=568 claimed inside a clean
        /// 1440px chat pane, gray-filling the right side).</summary>
        private readonly bool _paneScoped;
        /// <summary>Per column: pairs in which its pixels MATCHED at the accepted scroll
        /// offset. Content scrolls (matches at d); a contextual side rail that re-renders as
        /// the view moves changes WITHOUT moving — zero moved-evidence forever. This is the
        /// discriminator change-frequency can't provide.</summary>
        private int[]? _columnMovedEvidence;
        /// <summary>Per column: pairs where its STRUCTURED pixels failed to match at the
        /// scroll offset — the positive signature of a rail (contextual or static). Flat
        /// columns count in neither array.</summary>
        private int[]? _columnUnmovedStructured;
        private int _columnPairs;
        private readonly FixedRail _nearRail = new(false);
        private readonly FixedRail _farRail = new(true);
        private int _previousAppendWidth;

        private ScrollDirection? _direction;
        private readonly StitchBuffer _stitch;
        // Keep the managed canvas for incremental previews and recovery.
        // Never export a native session that missed an accepted frame.
        private RustScrollSession? _rust = new();


        private void UseManagedCanvas()
        {
            _rust?.Dispose();
            _rust = null;
        }

        private readonly CanvasProfile _canvas = new();
        private readonly PreviewStrip? _strip;
        private readonly HorizontalStitchBuffer _horizontal;
        private readonly HorizontalCanvasProfile _horizontalCanvas = new();
        private readonly HorizontalPreviewStrip? _horizontalStrip;
        private readonly int _verticalLimit;
        private readonly int _horizontalLimit;
        private readonly System.Diagnostics.Stopwatch _previewClock = System.Diagnostics.Stopwatch.StartNew();

        private FrameSignature? _prevSig;
        private FrameSignature? _prevMatchSig;
        private ScrollConsensus.Workspace? _consensus;
        private SD.Bitmap? _lastFrame;      // most recent frame, kept for the final footer strip

        private enum Track { Tracking, Reviewing, Lost }
        private Track _state = Track.Tracking;
        private ScrollHint _lastHint = ScrollHint.None;
        /// <summary>Canvas row of the previous frame's top while Reviewing (-1 = unknown).
        /// Lets Reviewing traverse blank stretches by dead-reckoning verified frame-to-frame
        /// moves from the last absolute lock, instead of demanding an absolute re-lock
        /// against featureless canvas rows every step.</summary>
        private int _reviewPos = -1;
        private int _horizontalReviewPos = -1;
        // Resume Auto in the direction the user just chose, even when that
        // step only revisited captured content. Recovery nudges do not count.
        private bool _reviewBackward;

        private int _runningHeader;
        private int _runningFooter;
        // Footer growth stabilizer: a single coincidental detection spike must not permanently
        // shrink the matchable area (observed creep 73→334px on a 1005px region — a third of
        // every frame written off as "footer"). Grow only on agreement across consecutive
        // differing pairs; decay back when detections run consistently lower.
        private SD.Bitmap? _firstFrameKeep;
        private SD.Bitmap? _savedEdge;
        private bool _retryFractionalFrame;
        private int _footerGrowCandidate;
        private int _footerGrowStreak;
        private int _footerShrinkStreak;
        private int _footerShrinkMax;
        private int _verticalLeftMatchInset;
        private int _verticalRightMatchInset;
        private int _runningLeftBand;
        private int _runningRightBand;
        private int _stitchedFrames;
        private double _pxPerNotch;
        private int _notches = 1; // start with one notch to calibrate px-per-notch
        private int _autoMisses;
        private int _identicalStreak;
        private bool _scrolledBeforeFrame;
        private long _framesSeen;

        // Auto-scroll input ladder. Injected wheel input is routed like hardware wheel — to
        // the window under the CURSOR (or the focus window, per the "scroll inactive
        // windows" setting) — and is silently discarded for elevated windows (UIPI), so it
        // can stop working mid-run when another window drifts over the cursor. When
        // injected scrolling produces NO movement we escalate: wheel input → WM_MOUSEWHEEL
        // posted straight to the window under the region (focus/routing-independent) →
        // activate + PageDown. "No movement" is only trusted as end-of-content after the
        // remaining methods have been probed too.
        private enum ScrollMethod { WheelInput, WheelMessage, PageKey }
        private ScrollMethod _method = ScrollMethod.WheelInput;
        private bool _methodProducedMovement;
        private bool _everMoved;      // any method ever scrolled this page
        private int _noEffectStreak;
        private int _healSteps;       // auto-recovery scrolls while Lost/Reviewing
        private int _lastSentNotches; // notches of the most recent injected step (dead-reckoning)
        /// <summary>Auto-Scroll axis discovery. There is one Auto-Scroll button, so when no
        /// axis was preset the loop has to find one: it drives the vertical axis first and,
        /// if the whole input ladder moves nothing, flips to horizontal and runs the ladder
        /// again before declaring the end. Once a frame actually matches, _direction locks
        /// and neither field is consulted again.</summary>
        private bool _autoAxisHorizontal;
        private ScrollHeading _lastRequest;
        private bool _probeOpposite;
        private int _unchangedPolls;
        private IDisposable? _timerResolution;
        private ulong? _lastProbe;     // sparse hash of the last manual-mode frame (pause fast path)

        private readonly Func<SD.Rectangle, SD.Bitmap> _grab;
        private readonly Func<SD.Point> _cursor;
        /// <summary>Test seam: receives (delta, horizontal) instead of real wheel input.</summary>
        private readonly Action<int, bool>? _scrollInput;
        // Up and left are normalized into forward stitch coordinates. Reverse
        // the canvas only when crossing its first edge, never on a review bounce.
        private bool _reverse;
        private SD.RotateFlipType Flip => _direction == ScrollDirection.Horizontal
            ? SD.RotateFlipType.RotateNoneFlipX : SD.RotateFlipType.RotateNoneFlipY;
        private readonly Controls _controls;
        private SeamMatch _match;
        private string SizeText => _direction == ScrollDirection.Horizontal
            ? $"{Math.Min(_horizontalLimit, _horizontal.Width + _runningRightBand)} × {_region.Height} px"
            : $"{_region.Width} × {Math.Min(_verticalLimit, _stitch.Height + _runningFooter)} px";

        private ScrollHeading CurrentHeading => ScrollCaptureCommand.Heading(_direction,
            _reverse ^ (_state == Track.Reviewing && _reviewBackward));

        private string Progress
        {
            get
            {
                var heading = CurrentHeading;
                if (heading == ScrollHeading.Detect) heading = _controls.Requested;
                return heading == ScrollHeading.Detect ? $"Detecting direction  ·  {SizeText}" : $"{heading}  ·  {SizeText}";
            }
        }

        public Loop(SD.Rectangle region, ScrollDirection? presetDirection, Func<bool> autoScroll,
            Action<string> status, Action<ScrollHint> hint, Action<SD.Bitmap>? preview,
            CancellationToken ct, Func<SD.Rectangle, SD.Bitmap>? frameSource, bool paneScoped,
            Func<SD.Point>? cursorSource, Action<int, bool>? scrollInput,
            bool reverse, Controls controls)
        {
            _controls = controls;
            _region = region;
            _paneScoped = paneScoped;
            _direction = reverse && presetDirection is null ? ScrollDirection.Vertical : presetDirection;
            _autoScroll = autoScroll;
            _status = status;
            _hint = hint;
            _preview = preview;
            _ct = ct;
            _grab = frameSource ?? CaptureService.CaptureScreenRegionWithoutLayeredWindows;
            _cursor = cursorSource ?? CursorPoint;
            _scrollInput = scrollInput;
            _reverse = reverse;
            _verticalLimit = ScrollingCaptureLimits.MaxLengthForCrossAxis(region.Width);
            _horizontalLimit = ScrollingCaptureLimits.MaxLengthForCrossAxis(region.Height);
            _stitch = new StitchBuffer(region.Width, _verticalLimit);
            _horizontal = new HorizontalStitchBuffer(region.Height, _horizontalLimit);
            if (preview is not null)
            {
                _strip = new PreviewStrip(region.Width);
                _horizontalStrip = new HorizontalPreviewStrip(region.Height);
            }
        }

        public SD.Bitmap? Run()
        {
            Log.Info($"Scroll: start region={_region.Width}x{_region.Height} at ({_region.X},{_region.Y}) " +
                     $"direction={_direction?.ToString() ?? "auto-detect"}");
            var elapsed = System.Diagnostics.Stopwatch.StartNew();
            bool discard = false;
            long pausedMs = 0;
            long Clock() => _controls.Clock?.Invoke() ?? elapsed.ElapsedMilliseconds;
            long Now() => Clock() - pausedMs;
            bool Resume()
            {
                if (!_controls.Paused) return true;
                _status($"Paused  ·  {SizeText}");
                long pauseStart = Clock();
                while (_controls.Paused && !_ct.IsCancellationRequested)
                {
                    if (EscPressed()) { discard = true; break; }
                    Sleep(ManualPollMs);
                }
                pausedMs += Clock() - pauseStart;
                if (discard || _ct.IsCancellationRequested) return false;
                _status(Progress);
                return true;
            }
            bool WaitForPoll(int ms)
            {
                Sleep(ms);
                discard = EscPressed();
                return !discard && !_ct.IsCancellationRequested && Resume();
            }

            while (Now() < ManualTimeoutMs)
            {
                if (EscPressed()) { discard = true; break; }
                if (_ct.IsCancellationRequested) break; // Done — finalize with result

                if (!Resume()) break;
                long frameStart = Now();
                var frame = _scrolledBeforeFrame && _lastFrame != null
                    ? PollAfterScroll(_lastFrame, GrabFrame, WaitForPoll, Now)
                    : GrabFrame();
                if (frame is null)
                {
                    if (!discard && !_ct.IsCancellationRequested)
                        _status("Stopped — the page kept moving. Captured through the last stable frame.");
                    break;
                }
                try
                {
                    // A stable screen can still contain deferred text. Only
                    // suspicious lists pay for this second observation window.
                    if ((_scrolledBeforeFrame || (_lastFrame is null && _autoScroll())) &&
                        !HorizontalAxis && ViewportContent.HasPendingEntry(frame))
                    {
                        _status($"Waiting for content…  ·  {SizeText}");
                        long start = Now();
                        while (Now() - start < 1350 && WaitForPoll(80))
                        {
                            var next = GrabFrame();
                            frame.Dispose();
                            frame = next;
                            if (!ViewportContent.HasPendingEntry(frame)) break;
                        }
                        if (discard || (_ct.IsCancellationRequested && _lastFrame is not null)) break;
                        _status(Progress);
                    }
                    _match = default;
                    // A sparse probe avoids a full signature and match while paused.
                    bool skip = false;
                    if (!_scrolledBeforeFrame)
                    {
                        ulong probe = ScrollMatcher.SparseProbe(frame);
                        skip = probe == _lastProbe && !_retryFractionalFrame;
                        _unchangedPolls = skip ? _unchangedPolls + 1 : 0;
                        _lastProbe = probe;
                    }
                    else _lastProbe = null;

                    if (!skip && !(_direction == ScrollDirection.Horizontal
                        ? ProcessHorizontal(frame) : ProcessVertical(frame)))
                        break;
                }
                finally
                {
                    // Only an adopted frame survives this iteration. The next adoption
                    // disposes it, or the loop does so on cancellation or failure.
                    if (!ReferenceEquals(frame, _lastFrame)) frame.Dispose();
                }

                if (_ct.IsCancellationRequested) break;
                if (EscPressed()) { discard = true; break; }
                if (!Resume() || !Pace(Now() - frameStart)) break; // injects auto-scroll or sleeps the manual poll
            }

            if (!discard)
                AttachTrailingBandOnce();

            Log.Info($"Scroll: finished — {( _direction == ScrollDirection.Horizontal ? $"{_horizontal.Width}px wide" : $"{_stitch.Height}px tall")} " +
                     $"frames={_stitchedFrames} seen={_framesSeen} bands={_runningHeader}/{_runningFooter}/" +
                     $"{_runningLeftBand}/{_runningRightBand} method={_method} state={_state}{(discard ? " (discarded)" : "")}");

            if (discard) return null;
            bool horizontal = _direction == ScrollDirection.Horizontal;
            var result = horizontal ? _horizontal.Take() : _stitch.Take();
            try
            {
                bool shared = result is not null && _stitchedFrames > 1 &&
                    _rust?.FinishInto(result, _lastFrame, horizontal) == true;
                Unflip(result);
                if (result is not null)
                {
                    Unflip(_firstFrameKeep);
                    if (!shared) DeduplicateStaticRails(result, horizontal);
                }
                return result;
            }
            catch
            {
                result?.Dispose();
                throw;
            }
        }

        public void Dispose()
        {
            UseManagedCanvas();
            _timerResolution?.Dispose();
            _lastFrame?.Dispose();
            _firstFrameKeep?.Dispose();
            _savedEdge?.Dispose();
            _horizontal.Dispose();
            _stitch.Dispose();
            _strip?.Dispose();
            _horizontalStrip?.Dispose();
        }

        /// <summary>Puts a reverse capture back the right way up, once, at the end.</summary>
        private SD.Bitmap? Unflip(SD.Bitmap? image)
        {
            if (_reverse)
                image?.RotateFlip(Flip);
            return image;
        }

        // ------------------------------------------------------------ frames

        private SD.Bitmap GrabFrame()
        {
            var frame = _grab(_region);
            try
            {
                // The stored pre-scroll frame is already in stitch coordinates.
                if (_reverse) frame.RotateFlip(Flip);
                return frame;
            }
            catch
            {
                frame.Dispose();
                throw;
            }
        }

        // ------------------------------------------------------------ vertical

        /// <summary>Handles one vertical (or not-yet-locked) frame. Returns false to end the capture.</summary>
        private bool ProcessVertical(SD.Bitmap frame)
        {
            _framesSeen++;
            var sig = FrameSignature.Build(frame);
            FrameSignature matchSig = sig;
            bool auto = _scrolledBeforeFrame;

            if (_prevSig is null)
            {
                if (_rust?.Track(frame) is null) UseManagedCanvas();
                AdoptFirstFrame(frame, sig);
                return true;
            }

            bool retrying = _retryFractionalFrame;
            _retryFractionalFrame = false;
            bool identical = ScrollMatcher.Identical(_prevSig, sig);
            if (identical && _direction is null && _state == Track.Lost)
            {
                _state = Track.Tracking;
                SetHint(ScrollHint.None);
            }
            int? sharedDelta = _rust?.Track(frame);
            if (!sharedDelta.HasValue) UseManagedCanvas();
            if (!identical)
                _match = MeasureSeam(frame, false, _runningHeader, _runningFooter);
            // Keep real per-lane confidence for calibration and prefer a
            // measured adjacent seam to a distant alias in a repeated list.
            if (_match.Offset > 0 && sharedDelta != _match.Offset)
                UseManagedCanvas();
            if (sharedDelta > 0 && _match.Offset == 0 && _state == Track.Tracking)
            {
                identical = false;
                _match = new SeamMatch(sharedDelta.Value, 1, 1, false);
            }
            bool local = !identical && _state == Track.Tracking && _match.Offset == 0 &&
                (sharedDelta == 0 || ViewportContent.LocalChange(_lastFrame!, frame));
            if (!identical && _match.Offset == 0 && (_state != Track.Lost || _direction is null))
            {
                var back = MeasureSeam(frame, false, _runningHeader, _runningFooter, backward: true);
                if (!local && back.Offset == 0 && !back.Ambiguous && !_match.Ambiguous)
                {
                    int d = ScrollMatcher.FindOffset(sig, _prevSig, _runningHeader, _runningFooter);
                    if (d > 0) back = new SeamMatch(d, 0, 0, false);
                }
                if (back.Offset > 0)
                {
                    _direction = ScrollDirection.Vertical;
                    int position = _state == Track.Reviewing ? _reviewPos :
                        _canvas.Height + _runningFooter - sig.Height;
                    if (position >= back.Offset)
                    {
                        _state = Track.Reviewing;
                        _reviewPos = position - back.Offset;
                        if (!auto) _reviewBackward = true;
                        _healSteps = 0;
                        SetHint(ScrollHint.AlreadyCaptured);
                        var inset = _verticalLeftMatchInset > 0 || _verticalRightMatchInset > 0
                            ? FrameSignature.Build(frame, _verticalLeftMatchInset, _verticalRightMatchInset) : sig;
                        FinishVerticalFrame(frame, sig, inset);
                        return true;
                    }
                    ReverseCanvas(frame);
                    sig = matchSig = FrameSignature.Build(frame);
                    _match = back with { Offset = back.Offset - position };
                    // The adjacent pair moved farther than the new overhang.
                    // Band detection needs the actual displacement, so reuse the
                    // established bands when crossing from inside the canvas.
                    if (_stitchedFrames > 1)
                    {
                        if (_verticalLeftMatchInset > 0 || _verticalRightMatchInset > 0)
                            matchSig = FrameSignature.Build(frame, _verticalLeftMatchInset, _verticalRightMatchInset);
                        AppendVertical(frame, matchSig, _match.Offset, _runningHeader, _runningFooter);
                        FinishVerticalFrame(frame, sig, matchSig);
                        return _stitch.Height < _verticalLimit || EndAtCap();
                    }
                }
            }
            // Sparse sideways movement can look like a local update to the vertical
            // tracker. Try the input axis before refreshing away the last frame.
            if (!identical && _direction is null && _match.Offset == 0 &&
                LockHorizontalIfMatched(frame, out bool keepGoing))
                return keepGoing;
            if (identical || (local && _match.Offset == 0))
            {
                if (!identical)
                {
                    if (_stitchedFrames > 1) _rust?.BeforeRefresh(_lastFrame!);
                    var refreshed = _verticalLeftMatchInset > 0 || _verticalRightMatchInset > 0
                        ? FrameSignature.Build(frame, _verticalLeftMatchInset, _verticalRightMatchInset) : sig;
                    int rows = Math.Min(_stitch.Height, sig.Height - _runningFooter - _runningHeader);
                    _stitch.Overwrite(frame, _runningHeader, rows, _stitch.Height - rows);
                    _canvas.Overwrite(refreshed, _runningHeader, rows, _canvas.Height - rows);
                    FinishVerticalFrame(frame, sig, refreshed);
                }
                if (!auto || _state != Track.Tracking)
                    return true; // manual pause / transient during auto-recovery

                // We injected scroll input and NOTHING moved. Two very different causes:
                // the page is at its end, or the injected input never reached the content
                // (Win11 24H2 SendInput-wheel bug can even START working and then die
                // mid-run — an unfocused window losing hover routing looks identical).
                // So "bottom" is only declared after the REMAINING input methods have been
                // probed and none of them moves the page either.
                if (_methodProducedMovement)
                {
                    if (++_identicalStreak >= EndOfContentStreak && !TryNextMethod())
                    {
                        Log.Info($"Scroll: end — reached {(_reverse ? "top" : "bottom")} at {_stitch.Height}px ({_stitchedFrames} frames, method={_method})");
                        _status($"Reached the {(_reverse ? "top" : "bottom")} — {_stitch.Height}px");
                        return false;
                    }
                }
                else if (++_noEffectStreak >= (_everMoved ? 2 : 1) && !TryNextMethod())
                {
                    Log.Info($"Scroll: end — no input method moved the content ({_stitch.Height}px, everMoved={_everMoved})");
                    _status(_everMoved
                        ? $"Reached the {(_reverse ? "top" : "bottom")} — {_stitch.Height}px"
                        : $"Nothing to scroll (or content can't be scrolled here) — {_stitch.Height}px");
                    return false;
                }
                return true;
            }
            _identicalStreak = 0;
            if (_match.Offset > 0) _probeOpposite = false;

            // Sidebars can dominate row matching even though the document beneath them moves.
            // Same-position evidence is only a provisional crop; a measured vertical shift
            // must confirm a stationary region before it becomes part of the running layout.
            StationaryViewportRegions provisionalRegions = _match.Offset > 0 || _lastFrame is null
                ? default
                : StationaryViewportDetector.Detect(_lastFrame, frame);
            int provisionalLeft = Math.Max(_verticalLeftMatchInset, provisionalRegions.LeftMatchInset);
            int provisionalRight = Math.Max(_verticalRightMatchInset, provisionalRegions.RightMatchInset);
            FrameSignature previousMatch = _prevSig;
            FrameSignature currentMatch = sig;
            if (_match.Offset == 0 && _lastFrame is not null &&
                (provisionalLeft > FrameSignature.SideMargin(sig.Width) ||
                 provisionalRight > FrameSignature.SideMargin(sig.Width)))
            {
                previousMatch = FrameSignature.Build(_lastFrame, provisionalLeft, provisionalRight);
                currentMatch = FrameSignature.Build(frame, provisionalLeft, provisionalRight);
            }
            // Calibration prior for repetitive content (auto mode only): we injected a
            // known number of wheel notches, so the expected offset breaks NCC peak ties.
            int expectedOffset = auto && _pxPerNotch > 0 && _lastSentNotches > 0
                ? (int)Math.Round(_lastSentNotches * _pxPerNotch)
                : 0;
            int matchedOffset = _match.Offset;
            if (matchedOffset == 0 && !_match.Ambiguous && _lastFrame is not null)
            {
                FixedBands provisional = FixedRegionDetector.DetectVertical(_lastFrame, frame);
                int legacyFooter = ImageStitcher.DetectConstantBottomBandFromHashes(
                    _prevSig.RowHash, sig.RowHash);
                if (legacyFooter > 0 && !BandHasContent(sig, legacyFooter))
                    legacyFooter = 0;
                int provisionalHeader = Math.Min(Math.Max(_runningHeader, provisional.Leading), sig.Height / 3);
                int provisionalFooter = Math.Min(Math.Max(_runningFooter,
                    Math.Max(Math.Max(provisional.Trailing, legacyFooter), provisionalRegions.BottomOverlay)),
                    sig.Height / 3);
                matchedOffset = ScrollMatcher.FindOffset(previousMatch, currentMatch,
                    provisionalHeader, provisionalFooter, expectedOffset);
            }
            int header = _runningHeader;
            int footer = _runningFooter;
            if (matchedOffset > 0 && _lastFrame is not null && _state == Track.Tracking)
            {
                FixedBands refined = FixedRegionDetector.DetectVertical(_lastFrame, frame, matchedOffset);
                StationaryViewportRegions refinedRegions = StationaryViewportDetector.Detect(
                    _lastFrame, frame, matchedOffset);
                int candidateHeader = Math.Min(Math.Max(_runningHeader, refined.Leading), sig.Height / 3);
                int candidateFooter = StabilizedFooter(
                    StationaryViewportDetector.FooterExtent(refined.Trailing, refinedRegions.BottomOverlay), sig.Height / 3);
                // A canvas re-lock or a few polluted early pairs can push the first verified
                // offset past frame 1 (seen live: re-lock on frame 2 meant the sidebar never
                // locked and kept hijacking the matcher). Allow the lock on any early frame;
                // only the frame-1 case can also rebuild the canvas profile.
                bool canLockSidebars = !_paneScoped && _stitchedFrames <= SidebarLockMaxFrames &&
                    _verticalLeftMatchInset == 0 && _verticalRightMatchInset == 0;
                // Bands are immutable once locked. (A "grow on later agreement" variant
                // ratcheted to 60% of the window live: while the user pauses, consecutive
                // near-identical pairs measure everything as stationary — do NOT retry it.)
                // Sidebar RENDER bands are gone for good: the compositor that repainted
                // "stationary sidebars" misfired on every real capture it touched (gray
                // fills over content, mid-panel slices). Multi-pane selections are handled
                // by pane-scoping (Alt-click a pane); match INSETS below survive — they
                // only exclude static columns from row hashing, never touch pixels.
                int candidateLeftMatch = _verticalLeftMatchInset > 0
                    ? _verticalLeftMatchInset
                    : canLockSidebars ? refinedRegions.LeftMatchInset : 0;
                int candidateRightMatch = _verticalRightMatchInset > 0
                    ? _verticalRightMatchInset
                    : canLockSidebars ? refinedRegions.RightMatchInset : 0;
                FrameSignature refinedPrevious = _prevSig;
                FrameSignature refinedCurrent = sig;
                bool insetsChanged = _verticalLeftMatchInset != candidateLeftMatch ||
                    _verticalRightMatchInset != candidateRightMatch;
                int margin = FrameSignature.SideMargin(sig.Width);
                if (candidateLeftMatch > margin || candidateRightMatch > margin)
                {
                    bool sameAsProvisional = _match.Offset == 0 &&
                        Math.Max(candidateLeftMatch, margin) == Math.Max(provisionalLeft, margin) &&
                        Math.Max(candidateRightMatch, margin) == Math.Max(provisionalRight, margin);
                    refinedCurrent = sameAsProvisional ? currentMatch : FrameSignature.Build(frame,
                        candidateLeftMatch, candidateRightMatch);
                    if (_match.Offset == 0 || (_stitchedFrames == 1 && insetsChanged))
                        refinedPrevious = sameAsProvisional ? previousMatch : FrameSignature.Build(_lastFrame,
                            candidateLeftMatch, candidateRightMatch);
                }
                int verifiedOffset = _match.Offset > 0 ? _match.Offset :
                    ScrollMatcher.FindOffset(refinedPrevious, refinedCurrent,
                        candidateHeader, candidateFooter, expectedOffset);
                if (verifiedOffset > 0)
                {
                    matchedOffset = verifiedOffset;
                    header = candidateHeader;
                    footer = candidateFooter;
                    if (_stitchedFrames == 1 && insetsChanged)
                    {
                        // Rebuild the one-frame canvas profile with the inset signature so
                        // re-locking matches what future frames hash.
                        _canvas.Retract(_canvas.Height);
                        _canvas.Append(refinedPrevious, 0, refinedPrevious.Height);
                        _prevMatchSig = refinedPrevious;
                    }
                    _verticalLeftMatchInset = candidateLeftMatch;
                    _verticalRightMatchInset = candidateRightMatch;
                    matchSig = refinedCurrent;
                }
            }
            if (matchSig == sig &&
                (_verticalLeftMatchInset > FrameSignature.SideMargin(sig.Width) ||
                 _verticalRightMatchInset > FrameSignature.SideMargin(sig.Width)) &&
                _lastFrame is not null)
            {
                matchSig = FrameSignature.Build(frame,
                    _verticalLeftMatchInset, _verticalRightMatchInset);
            }
            _runningHeader = header;

            // A footer can only be DETECTED from the second frame on, so the rows appended
            // before detection (frame 1's bottom, or any append made with a smaller band)
            // carry the footer misclassified as body — and they sit exactly at the stitch
            // tail. Retract them; AttachFooterOnce puts the footer back at the very end.
            // When the footer shrinks, recover the exposed rows from the
            // current overlap before appending. Otherwise every shrink
            // silently shortens the canvas by the difference.
            if (footer < _runningFooter && matchedOffset > 0)
            {
                int from = sig.Height - _runningFooter - matchedOffset;
                int rows = Math.Min(_runningFooter - footer, _verticalLimit - _stitch.Height);
                if (from < header) return UncertainJoin();
                _stitch.Append(frame, from, rows);
                _canvas.Append(matchSig, from, rows);
                _strip?.Append(frame, from, rows);
                _runningFooter = footer;
            }
            if (footer > _runningFooter && _stitch.Height > 1)
            {
                int delta = Math.Min(footer - _runningFooter, _stitch.Height - 1);
                _stitch.Retract(delta);
                _canvas.Retract(delta);
                _strip?.Retract(delta);
                _runningFooter = footer; // recorded now so a failed match can't re-retract
            }

            if (_match.Ambiguous && _state == Track.Tracking)
            {
                return UncertainJoin();
            }

            // Direction auto-detection: before anything is stitched beyond frame 1, a frame
            // that won't align vertically but aligns horizontally locks horizontal mode.
            if (_direction is null && _stitchedFrames <= 1 && _lastFrame is not null)
            {
                int dv = matchedOffset;
                if (dv > 0)
                {
                    _direction = ScrollDirection.Vertical;
                    // Until the axis locks we retain frame one as the anchor.
                    if (_state == Track.Tracking && _match.Offset > 0)
                    {
                        AppendVertical(frame, matchSig, dv, header, footer);
                        if (auto) Recalibrate(dv);
                    }
                    else RelockAgainstCanvas(matchSig, frame, header, footer);
                    FinishVerticalFrame(frame, sig, matchSig);
                    return _stitch.Height < _verticalLimit || EndAtCap();
                }
                // No shared content yet. Keep frame one as the anchor so a
                // later pair beyond a gap cannot silently replace the start.
                if (auto) _state = Track.Lost;
                SetHint(ScrollHint.SlowDown);
                return true;
            }

            // A large fractional NCC peak means this frame was grabbed MID smooth-scroll
            // animation — appending it would tear the join by the sub-pixel drift. Skip it
            // once only if another similar step will leave ample overlap. Never send
            // a second auto step before accepting the settled result of the first.
            if (_match.Offset == 0 && matchedOffset > 0 && _state == Track.Tracking &&
                !auto && ScrollMatcher.LastPeakFraction > 0.25f && !retrying &&
                matchedOffset * 3 < sig.Height - header - footer)
            {
                _retryFractionalFrame = true;
                Log.Info($"Scroll: mid-animation frame (peak fraction {ScrollMatcher.LastPeakFraction:0.00}) — re-grabbing");
                return true;
            }

            switch (_state)
            {
                case Track.Tracking:
                    int d = matchedOffset;
                    if (d > 0)
                    {
                        AppendVertical(frame, matchSig, d, header, footer);
                        if (auto)
                            Recalibrate(d);
                    }
                    else if (auto)
                    {
                        if (!HandleAutoMiss(frame, matchSig, header, footer))
                            return false;
                    }
                    else
                    {
                        RelockAgainstCanvas(matchSig, frame, header, footer);
                    }
                    break;

                case Track.Reviewing:
                    ProcessReviewing(frame, matchSig, header, footer, auto);
                    break;

                case Track.Lost:
                    RelockAgainstCanvas(matchSig, frame, header, footer);
                    break;
            }

            FinishVerticalFrame(frame, sig, matchSig);
            if (_stitch.Height >= _verticalLimit)
                return EndAtCap();
            return true;
        }

        /// <summary>
        /// Does this frame align horizontally against the previous one? If it does, the run
        /// commits to <see cref="ScrollDirection.Horizontal"/> and <paramref name="keepGoing"/>
        /// carries the horizontal path's own answer. Callers must own <c>_lastFrame</c>.
        /// </summary>
        private bool LockHorizontalIfMatched(SD.Bitmap frame, out bool keepGoing)
        {
            keepGoing = true;
            FixedBands bands = FixedRegionDetector.DetectHorizontal(_lastFrame!, frame);
            var movement = HorizontalMovement(frame, bands.Leading, bands.Trailing);
            if (movement.Offset == 0)
                return false;
            UseManagedCanvas();
            _rust = new();
            _direction = ScrollDirection.Horizontal;
            _state = Track.Tracking;
            AdoptFirstHorizontalFrame(_lastFrame!);
            _stitch.Dispose();
            keepGoing = ProcessHorizontal(frame, movement);
            return true;
        }

        private void AdoptFirstFrame(SD.Bitmap frame, FrameSignature sig)
        {
            if (!_paneScoped)
            {
                // Ground truth for the finish-time rail composite: the rail exactly as it
                // looked when the capture started, untouched by seams/retracts/heals.
                _firstFrameKeep?.Dispose();
                _firstFrameKeep = (SD.Bitmap)frame.Clone();
            }
            _stitch.Append(frame, 0, frame.Height);
            _canvas.Append(sig, 0, sig.Height);
            _strip?.Append(frame, 0, frame.Height);
            _stitchedFrames = 1;
            _prevSig = sig;
            _prevMatchSig = sig;
            _lastFrame = frame; // owned; disposed when replaced
            PushPreview(force: true);
            _status(Progress);
        }

        private void FinishVerticalFrame(SD.Bitmap frame, FrameSignature sig, FrameSignature matchSig)
        {
            RememberEdge();
            _prevSig = sig;
            _prevMatchSig = matchSig;
            _lastFrame?.Dispose();
            _lastFrame = frame;
            PushPreview(force: false);
        }

        /// <summary>
        /// Finish-time rail de-duplication on whole-run evidence: a contiguous edge cluster
        /// of columns that never changed between ANY consecutive accepted frames is a static
        /// side rail (or blank margin). It appears once (the stitch's first viewport already
        /// has it) and the repeats below are painted over with its dominant color — the
        /// CleanShot look. Content is safe by construction: scrolled content changes its
        /// columns on every step, so its columns can never qualify.
        /// </summary>
        /// <summary>
        /// Per column, sampled: did this column's pixels MATCH at the accepted scroll offset
        /// (current[y] ≈ previous[y+d])? Content scrolls, so it matches; a contextual rail
        /// that re-renders as the view moves changes WITHOUT matching. Blank columns match
        /// trivially and accumulate evidence — correct, blank margins must never be cropped.
        /// </summary>
        private unsafe void AccumulateMovedEvidence(SD.Bitmap previous, SD.Bitmap current, int offset, int header, int footer)
        {
            int width = current.Width, height = current.Height;
            int yStart = header + 4;
            int yEnd = height - footer - offset - 4;
            if (yEnd - yStart < 40)
                return;
            _columnMovedEvidence ??= new int[width];
            var prevData = previous.LockBits(new SD.Rectangle(0, 0, width, height),
                System.Drawing.Imaging.ImageLockMode.ReadOnly,
                ImageStitcher.ReadFormat(previous));
            System.Drawing.Imaging.BitmapData? currData = null;
            try
            {
                currData = current.LockBits(new SD.Rectangle(0, 0, width, height),
                    System.Drawing.Imaging.ImageLockMode.ReadOnly,
                    ImageStitcher.ReadFormat(current));
                int samples = (width + 3) / 4;
                var prevSampled = new int[samples]; // luma of the previous sampled row
                var matchInf = new int[samples];
                var informative = new int[samples];
                var stationary = new int[samples];
                bool havePrevSampled = false;
                for (int y = yStart; y < yEnd; y += 4)
                {
                    byte* rowC = (byte*)currData.Scan0 + (nint)y * currData.Stride;
                    byte* rowP = (byte*)prevData.Scan0 + (nint)(y + offset) * prevData.Stride;
                    byte* sameRow = (byte*)prevData.Scan0 + (nint)y * prevData.Stride;
                    for (int x = 0; x < samples; x++)
                    {
                        int i = x * 16;
                        int luma = (rowC[i + 2] * 77 + rowC[i + 1] * 151 + rowC[i] * 28) >> 8;
                        // Only STRUCTURED samples vote: a flat rail background matches itself
                        // at any offset exactly like blank content margins do — neither may
                        // count as scroll evidence.
                        if (havePrevSampled && Math.Abs(luma - prevSampled[x]) > 10)
                        {
                            informative[x]++;
                            if (*(uint*)(rowC + i) == *(uint*)(sameRow + i)) stationary[x]++;
                            if (Math.Abs(rowC[i] - rowP[i]) <= 12 &&
                                Math.Abs(rowC[i + 1] - rowP[i + 1]) <= 12 &&
                                Math.Abs(rowC[i + 2] - rowP[i + 2]) <= 12)
                                matchInf[x]++;
                        }
                        prevSampled[x] = luma;
                    }
                    havePrevSampled = true;
                }
                _columnUnmovedStructured ??= new int[width];
                for (int x = 0; x < samples; x++)
                {
                    if (informative[x] < 5)
                        continue; // flat column — neutral, votes for nothing
                    bool moved = matchInf[x] >= informative[x] * 85 / 100;
                    // A perfectly periodic background can match both positions.
                    // It proves neither a rail nor a moving document column.
                    if (moved && stationary[x] == informative[x]) continue;
                    for (int k = x * 4; k < Math.Min(width, (x + 1) * 4); k++)
                    {
                        if (moved)
                            _columnMovedEvidence[k]++;
                        else
                            _columnUnmovedStructured[k]++;
                    }
                }
            }
            finally
            {
                previous.UnlockBits(prevData);
                if (currData is not null) current.UnlockBits(currData);
            }
        }

        private void ObserveRails(SD.Bitmap frame, bool horizontal, int offset)
        {
            if (_paneScoped || _lastFrame is null) return;
            _nearRail.Observe(_lastFrame, frame, horizontal, offset);
            _farRail.Observe(_lastFrame, frame, horizontal, offset);
        }

        private void DeduplicateStaticRails(SD.Bitmap result, bool horizontal)
        {
            if (_paneScoped || _firstFrameKeep is null || _stitchedFrames < 3) return;
            int length = horizontal ? result.Width : result.Height;
            int viewport = horizontal ? _firstFrameKeep.Width : _firstFrameKeep.Height;
            int cross = horizontal ? result.Height : result.Width;
            if (length <= viewport) return;

            // Exact stationary evidence also works on horizontal tables. Keep
            // the older motion-based fallback for animated vertical sidebars.
            int Band(FixedRail rail, bool fromLeft)
            {
                if (rail.Extent > 0) return rail.Extent;
                if (horizontal || _columnPairs < 3) return 0;
                int width = EdgeUnmovedCluster(fromLeft);
                return width >= 64 && width <= cross * 3 / 5 ? width : 0;
            }
            int near = Band(_nearRail, true), far = Band(_farRail, false);
            if (near + far == 0 || near + far >= cross) return;
            using var graphics = SD.Graphics.FromImage(result);
            graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
            foreach ((int start, int size) in new[] { (0, near), (cross - far, far) })
            {
                if (size == 0) continue;
                SD.Rectangle Slice(int at, int count) => horizontal
                    ? new(at, start, count, size) : new(start, at, size, count);
                var source = Slice(0, viewport);
                graphics.DrawImage(_firstFrameKeep, source, source, SD.GraphicsUnit.Pixel);
                using var band = _firstFrameKeep.Clone(source, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
                using var brush = new SD.SolidBrush(StationaryViewportCompositor.DominantColor(band, sourcePixel: true));
                graphics.FillRectangle(brush, Slice(viewport, length - viewport));
            }
        }

        /// <summary>
        /// Crop span from the edge: walk inward over columns that never moved with the
        /// scroll (structured-unmoved or flat), and crop only to the INNERMOST
        /// structured-unmoved column (+pad). Neutral blank runs never extend a crop past
        /// the rail's real content — blank content margins must survive — and a cluster
        /// with too little structured-unmoved anchor is no rail at all.
        /// </summary>
        private int EdgeUnmovedCluster(bool fromLeft)
        {
            if (_columnMovedEvidence is null || _columnUnmovedStructured is null)
                return 0;
            int[] moved = _columnMovedEvidence;
            int[] unmoved = _columnUnmovedStructured;
            int width = moved.Length;
            int flicker = 0, unmovedColumns = 0;
            var candidates = new List<int>();
            for (int i = 0; i < width; i++)
            {
                int x = fromLeft ? i : width - 1 - i;
                if (moved[x] > 1)
                {
                    if (++flicker > 3)
                        break;
                    continue;
                }
                if (unmoved[x] > 1)
                {
                    candidates.Add(i);
                    unmovedColumns++;
                }
            }
            if (candidates.Count == 0 || unmovedColumns < 48)
                return 0;

            // A rail's inner edge is followed by a clean GUTTER; a sparse content edge is
            // not (its neighbours scroll). Take the deepest structured-unmoved column whose
            // next 24 inward columns are all non-moving — this stops the band from
            // swallowing the first letters of sparse text (live regression 2026-08-07).
            for (int c = candidates.Count - 1; c >= 0; c--)
            {
                int start = candidates[c] + 1;
                bool gutter = true;
                for (int i = start; i < Math.Min(start + 24, width); i++)
                {
                    int x = fromLeft ? i : width - 1 - i;
                    if (moved[x] > 1)
                    {
                        gutter = false;
                        break;
                    }
                }
                if (gutter)
                    return candidates[c] + 1 + 8;
            }
            return 0;
        }

        private const int FooterSlack = 5;
        /// <summary>Latest stitched frame at which stationary side match-insets may still
        /// lock. ponytail: fixed small window — past this the stitch has too much
        /// full-width history for an inset change to leave matching consistent.</summary>
        private const int SidebarLockMaxFrames = 6;

        /// <summary>
        /// Footer band update with hysteresis. Growth needs the same detected value (±slack)
        /// on two consecutive differing pairs; a run of clearly-lower detections shrinks the
        /// band back (shrinking just widens future matching — no retraction needed).
        /// </summary>
        private int StabilizedFooter(int detected, int cap)
        {
            detected = Math.Min(detected, cap);
            // Initial adoption is immediate: the tail retract heals frame 1's misclassified
            // rows only while they are still the stitch tail. Hysteresis applies to GROWTH
            // beyond an established footer — that is where the runaway creep lived.
            if (_runningFooter == 0)
                return detected;
            if (detected > _runningFooter + FooterSlack)
            {
                _footerShrinkStreak = 0;
                if (_footerGrowStreak >= 1 && Math.Abs(detected - _footerGrowCandidate) <= FooterSlack)
                {
                    _footerGrowStreak = 0;
                    return detected;
                }
                _footerGrowCandidate = detected;
                _footerGrowStreak = 1;
                return _runningFooter;
            }
            _footerGrowStreak = 0;
            if (detected < _runningFooter - FooterSlack)
            {
                _footerShrinkMax = _footerShrinkStreak == 0 ? detected : Math.Max(_footerShrinkMax, detected);
                if (++_footerShrinkStreak >= 3)
                {
                    _footerShrinkStreak = 0;
                    return _footerShrinkMax;
                }
                return _runningFooter;
            }
            _footerShrinkStreak = 0;
            return Math.Max(_runningFooter, detected);
        }

        private void AppendVertical(SD.Bitmap frame, FrameSignature sig, int offset, int header, int footer)
        {
            // The newly revealed span is [h-footer-offset, h-footer). When the 32000px cap
            // clamps the row count, take rows from the TOP of that span (seam-adjacent) so
            // the last seam stays continuous.
            int newRows = Math.Min(offset, _verticalLimit - _stitch.Height);
            if (newRows <= 0)
                return;
            int srcStart = Math.Max(header, sig.Height - footer - offset);

            // Heal floating bottom chrome (pinned input bars, scroll-to-bottom buttons —
            // static elements ABOVE the contiguous footer band, which the footer model cannot
            // represent): earlier appends stamped them just above the seam; this frame has
            // TRUE content at that alignment, so overwrite the bottom of the overlap with it.
            // Scroll is top-down, so only the final frame's stamp survives — once, at the
            // true bottom. Top rows stay append-only: that is what keeps sticky headers out.
            // Keep the leading edge of the previous overlap. A header can
            // gain a shadow on the first tick, and rounded corners do not
            // occupy enough columns to qualify as a full-width fixed band.
            // In upward captures the jump button sits near the leading edge.
            // Keep the older, unobstructed half of the overlap there.
            int inset = _reverse ? Math.Max(16, (srcStart - header) / 2) : 16;
            int overlapAbove = Math.Max(0, srcStart - header - inset);
            int heal = Math.Min(Math.Min(overlapAbove, _match.Offset == offset
                ? sig.Height : sig.Height / 4), _stitch.Height);
            // Adaptive seam: extend the heal zone upward through rows where the canvas
            // DISAGREES with this frame (a ghost stamped above the fixed quarter), placing
            // the effective seam at a run of agreeing rows instead of a blind height/4 —
            // the scrollshot min-difference-cut idea on data we already have.
            int maxHeal = Math.Min(Math.Min(overlapAbove, sig.Height / 2), _stitch.Height);
            int agreeRun = 0;
            for (int h = heal + 1; h <= maxHeal && agreeRun < 8; h++)
            {
                int frameRow = srcStart - h;
                int canvasRow = _stitch.Height - h;
                if (frameRow < 0 || canvasRow < 0)
                    break;
                float disagree = Math.Abs(sig.Mean[frameRow] - _canvas.Mean[canvasRow]) +
                    Math.Abs(sig.Energy[frameRow] - _canvas.Energy[canvasRow]);
                if (disagree > 6f)
                {
                    heal = h;
                    agreeRun = 0;
                }
                else
                {
                    agreeRun++;
                }
            }
            _probeOpposite = false;
            _stitch.Append(frame, srcStart, newRows, heal);
            if (heal > 0)
                _canvas.Overwrite(sig, srcStart - heal, heal, _stitch.Height - newRows - heal);
            _canvas.Append(sig, srcStart, newRows);
            _strip?.Append(frame, srcStart, newRows);
            if (!_paneScoped)
            {
                int width = frame.Width;
                if (_previousAppendWidth == width)
                {
                    _columnPairs++;
                }
                if (_lastFrame is not null && _lastFrame.Width == frame.Width &&
                    _lastFrame.Height == frame.Height)
                {
                    ObserveRails(frame, horizontal: false, offset);
                    AccumulateMovedEvidence(_lastFrame, frame, offset, header, footer);
                }
                _previousAppendWidth = width;
            }
            _stitchedFrames++;
            _runningFooter = footer;
            _state = Track.Tracking;
            _reviewPos = -1;
            _reviewBackward = false;
            _autoMisses = 0;
            if (_scrolledBeforeFrame)
            {
                _methodProducedMovement = true; // this input method verifiably scrolls this page
                _everMoved = true;
                _noEffectStreak = 0;
            }
            _healSteps = 0;
            SetHint(ScrollHint.None);
            Log.Info($"Scroll: +{newRows}px (offset={offset} footer={footer}) total={_stitch.Height}px frames={_stitchedFrames}");
            string large = _stitch.Height >= VeryLargeThreshold ? " — screenshot is very large" : "";
            ReportSeam(offset, large);
        }

        /// <summary>Escalates to the next auto-scroll input method; false when exhausted.</summary>
        private bool TryNextMethod()
        {
            // PageDown only makes sense vertically; the wheel-message tier covers horizontal.
            ScrollMethod? next = _method switch
            {
                ScrollMethod.WheelInput => ScrollMethod.WheelMessage,
                ScrollMethod.WheelMessage when !HorizontalAxis && !_paneScoped => ScrollMethod.PageKey,
                _ => null,
            };
            if (next is null)
            {
                // At the bottom of a chat or the right edge of a table,
                // probe the opposite sign before giving up on this axis.
                // Once anything is stitched, an end is final.
                if (_controls.Requested != ScrollHeading.Detect ||
                    _everMoved || _stitchedFrames > 1 || _reverse ||
                    (_probeOpposite && (_direction is not null || _autoAxisHorizontal)))
                    return false;
                if (_probeOpposite)
                    _autoAxisHorizontal = true;
                _probeOpposite = !_probeOpposite;
                next = ScrollMethod.WheelInput;
            }
            Log.Info($"Scroll: input method {_method} had no effect — switching to {next}");
            _method = next.Value;
            _methodProducedMovement = false;
            _noEffectStreak = 0;
            _identicalStreak = 0;
            _pxPerNotch = 0; // recalibrate for the new method
            _notches = 1;
            return true;
        }

        /// <summary>
        /// The frame moved but wouldn't align to the previous frame. Try to find it anywhere
        /// in the stitched canvas: overhanging the end = a recovered fast scroll (append the
        /// overhang); fully inside = the user scrolled back up (append nothing, tell them);
        /// nowhere = lost, ask them to scroll back so a future frame re-locks.
        /// </summary>
        private void RelockAgainstCanvas(FrameSignature sig, SD.Bitmap frame, int header, int footer)
        {
            var l = ScrollMatcher.LocateInCanvas(_canvas, sig, int.MaxValue, header, footer);
            if (l is { NewRows: > 0 } overhang)
            {
                Log.Info($"Scroll: re-locked at canvas row {overhang.Position} (+{overhang.NewRows}px recovered)");
                AppendVertical(frame, sig, overhang.NewRows, header, footer);
            }
            else if (l is not null)
            {
                if (_state != Track.Reviewing)
                    Log.Info($"Scroll: frame is inside already-captured content (canvas row {l.Value.Position}) — reviewing");
                _state = Track.Reviewing;
                _reviewPos = l.Value.Position;
                SetHint(ScrollHint.AlreadyCaptured);
            }
            else
            {
                // From Reviewing, a single unlockable frame usually means mid-scroll blur or
                // a blank gap; either way the user needs to slow down / come back.
                if (_state != Track.Lost)
                    Log.Info($"Scroll: lost tracking at {_stitch.Height}px — waiting for the user to scroll back");
                _state = Track.Lost;
                _reviewPos = -1;
                SetHint(ScrollHint.SlowDown);
            }
        }

        /// <summary>
        /// Reviewing = the frame sits over already-captured content at a KNOWN canvas row.
        /// Prefer verified frame-to-frame moves to advance that position (dead-reckoning) —
        /// they keep working across blank stretches where an absolute canvas re-lock cannot
        /// verify anything. The moment the tracked position passes the canvas end, append
        /// the overhang and resume normal tracking.
        /// </summary>
        private void ProcessReviewing(SD.Bitmap frame, FrameSignature sig, int header, int footer, bool auto)
        {
            int d = _match.Offset > 0 ? _match.Offset :
                _reviewPos >= 0 ? ScrollMatcher.FindOffset(_prevMatchSig!, sig, header, footer) : 0;
            if (d > 0)
            {
                _reviewBackward = false;
                _reviewPos += d;
                _healSteps = 0; // verified progress — never time out mid-traversal
                if (!TryFinishReview(frame, sig, header, footer))
                    SetHint(ScrollHint.AlreadyCaptured);
                return;
            }

            if (auto && _reviewPos >= 0 && _pxPerNotch > 0 && _lastSentNotches > 0)
            {
                // No verified relative offset — typical mid-gap, where the two frames hold
                // content slivers that don't overlap each other. We injected a KNOWN number
                // of notches and px-per-notch is calibrated, so advance the tracked position
                // by the estimate. Bookkeeping only; any residual error lands inside the
                // blank stretch (invisible), and verified matches re-anchor as soon as
                // shared content returns.
                _reviewPos += (int)Math.Round(_pxPerNotch * _lastSentNotches);
                TryFinishReview(frame, sig, header, footer);
                return;
            }

            RelockAgainstCanvas(sig, frame, header, footer); // refresh the absolute lock / degrade honestly
        }

        /// <summary>Appends the overhang and resumes tracking once the dead-reckoned review
        /// position passes the canvas end. True when review finished.</summary>
        private bool TryFinishReview(SD.Bitmap frame, FrameSignature sig, int header, int footer)
        {
            int frameRows = sig.Height - header - footer;
            int overhang = _reviewPos + header + frameRows - _canvas.Height;
            if (overhang < 0) return false;
            if (overhang == 0)
            {
                _state = Track.Tracking;
                _reviewPos = -1;
                SetHint(ScrollHint.None);
                return true;
            }
            Log.Info($"Scroll: review reached the capture end (pos {_reviewPos}) — appending {overhang}px");
            AppendVertical(frame, sig, Math.Min(overhang, frameRows), header, footer);
            _reviewPos = -1;
            return true;
        }

        private bool HandleAutoMiss(SD.Bitmap frame, FrameSignature sig, int header, int footer)
        {
            if (ScrollMatcher.IsLowInformation(sig) && ScrollMatcher.IsLowInformation(_prevMatchSig!) && _pxPerNotch > 0)
            {
                // A blank stretch (whitespace page section): pixels can't measure the motion,
                // but we injected a known number of wheel notches and know px-per-notch from
                // calibration. Appending the estimate is visually exact on uniform content.
                int est = (int)Math.Round(_pxPerNotch * _lastSentNotches);
                est = Math.Clamp(est, 1, Math.Max(1, sig.Height - header - footer - 24));
                Log.Info($"Scroll: blank stretch — appending calibrated estimate of {est}px");
                AppendVertical(frame, sig, est, header, footer);
                return true;
            }

            // Same recovery as manual mode: locate the frame in the stitched canvas. This
            // repairs the case where the PREVIOUS step's motion couldn't be verified (e.g.
            // sampled mid-animation): the previous frame became the match anchor without
            // its rows being appended, so a naive prev-frame append would leave a hole.
            RelockAgainstCanvas(sig, frame, header, footer);
            if (_state == Track.Tracking)
                return true; // recovered — the overhang was appended, nothing lost

            _autoMisses++;
            _notches = Math.Max(1, _notches / 2); // smaller steps give the matcher more overlap
            Log.Info($"Scroll: auto miss {_autoMisses} (frames differ, no canvas lock) — notches now {_notches}, state={_state}");
            return true; // the Lost/Reviewing auto-heal in Pace() takes it from here
        }

        private void Recalibrate(int measuredOffset)
        {
            ScrollCalibrationResult calibration = ScrollCalibration.Update(_pxPerNotch,
                measuredOffset, Math.Max(1, _lastSentNotches), _region.Height, _runningHeader, _runningFooter);
            _pxPerNotch = calibration.PixelsPerNotch;
            if (_method == ScrollMethod.PageKey)
            {
                // One PageDown is the smallest key step; stop if its measured movement cannot
                // preserve the matcher's required overlap.
                _notches = calibration.CanPreserveOverlap ? 1 : 0;
                return;
            }
            _notches = calibration.Notches;
        }

        private bool EndAtCap()
        {
            string reason = _verticalLimit < ScrollingCaptureLimits.AbsoluteMaxLength
                ? "safe memory limit"
                : "maximum capture length";
            _status($"Reached the {reason} — {_stitch.Height}px");
            return false;
        }

        // On a reversal the last observed frame can be in the middle of the
        // document. Keep the actual endpoint's footer (or frozen column),
        // including its shadow state, until we extend that edge again.
        private void RememberEdge()
        {
            if (_state == Track.Tracking)
            {
                _savedEdge?.Dispose();
                _savedEdge = null;
                return;
            }
            if (_lastFrame is null || _savedEdge is not null) return;
            int w = _lastFrame.Width, h = _lastFrame.Height;
            var band = _direction == ScrollDirection.Horizontal
                ? new SD.Rectangle(w - _runningRightBand, 0, _runningRightBand, h)
                : new SD.Rectangle(0, h - _runningFooter, w, _runningFooter);
            if (band.Width > 0 && band.Height > 0)
                _savedEdge = _lastFrame.Clone(band, _lastFrame.PixelFormat);
        }

        /// <summary>Trailing fixed chrome was excluded from every seam; put it back exactly once.</summary>
        private void AttachTrailingBandOnce()
        {
            var edge = _savedEdge ?? _lastFrame;
            if (edge is null) return;
            if (_direction == ScrollDirection.Horizontal)
            {
                if (_runningRightBand <= 0 || _horizontal.Width + _runningRightBand > _horizontalLimit)
                    return;
                _horizontal.Append(edge, edge.Width - _runningRightBand, _runningRightBand);
                return;
            }
            if (_runningFooter <= 0)
                return;
            if (_stitch.Height + _runningFooter > _verticalLimit)
                return;
            _stitch.Append(edge, edge.Height - _runningFooter, _runningFooter);
        }

        // ------------------------------------------------------------ horizontal

        /// <summary>Horizontal capture mirrors the vertical recovery state machine: append
        /// aligned movement, re-lock anywhere in the captured canvas after a miss, and treat
        /// reverse movement as review rather than duplicating columns.</summary>
        private bool ProcessHorizontal(SD.Bitmap frame, SeamMatch? initial = null)
        {
            _framesSeen++;
            bool auto = _scrolledBeforeFrame;
            ulong[] columns = ImageStitcher.ComputeColumnHashes(frame);
            if (_horizontal.Width == 0)
            {
                AdoptFirstHorizontalFrame(frame, columns);
                _lastFrame = frame;
                return true;
            }

            bool identical = ImageStitcher.FramesIdentical(_lastFrame!, frame);
            int? sharedDelta = _rust?.Track(frame, horizontal: true);
            if (!sharedDelta.HasValue) UseManagedCanvas();
            if (!identical) _match = initial ?? HorizontalMovement(frame, _runningLeftBand, _runningRightBand);
            if (_match.Offset != 0 && sharedDelta != _match.Offset)
                UseManagedCanvas();
            if (sharedDelta > 0 && _match.Offset == 0 && _state == Track.Tracking)
                _match = new SeamMatch(sharedDelta.Value, 1, 1, false);
            if (identical || (_state == Track.Tracking && _match is { Offset: 0, Ambiguous: false } &&
                (sharedDelta == 0 || ViewportContent.LocalChange(_lastFrame!, frame))))
            {
                if (!identical)
                {
                    if (_stitchedFrames > 1) _rust?.BeforeRefresh(_lastFrame!);
                    // A late tile can replace its placeholder after the
                    // last wheel tick. Refresh pixels and hashes together.
                    int count = Math.Min(_horizontal.Width, frame.Width - _runningLeftBand - _runningRightBand);
                    _horizontal.Retract(count);
                    _horizontalCanvas.Retract(count);
                    _horizontal.Append(frame, _runningLeftBand, count);
                    _horizontalCanvas.Append(columns, _runningLeftBand, count);
                    _lastFrame!.Dispose();
                    _lastFrame = frame;
                }
                if (!auto || _state != Track.Tracking)
                    return true;

                if (_methodProducedMovement)
                {
                    if (++_identicalStreak >= EndOfContentStreak && !TryNextMethod())
                    {
                        _status($"Reached the {(_reverse ? "left" : "right")} edge — {_horizontal.Width}px wide");
                        return false;
                    }
                }
                else if (++_noEffectStreak >= (_everMoved ? 2 : 1) && !TryNextMethod())
                {
                    _status(_everMoved
                        ? $"Reached the {(_reverse ? "left" : "right")} edge — {_horizontal.Width}px wide"
                        : $"Nothing to scroll (or content can't be scrolled here) — {_horizontal.Width}px wide");
                    return false;
                }
                return true;
            }
            _identicalStreak = 0;

            int offset = _match.Offset;
            if (offset < 0)
            {
                var back = _match with { Offset = -offset };
                _match = default;
                offset = 0;
                if (_state != Track.Lost)
                {
                    int position = _state == Track.Reviewing ? _horizontalReviewPos :
                        _horizontalCanvas.Width + _runningRightBand - frame.Width;
                    if (position >= back.Offset)
                    {
                        _state = Track.Reviewing;
                        _horizontalReviewPos = position - back.Offset;
                        RememberEdge();
                        if (!auto) _reviewBackward = true;
                        _healSteps = 0;
                        SetHint(ScrollHint.AlreadyCaptured);
                        _lastFrame!.Dispose();
                        _lastFrame = frame;
                        return true;
                    }
                    ReverseCanvas(frame);
                    Array.Reverse(columns);
                    offset = back.Offset - position;
                    _match = back with { Offset = offset };
                }
            }
            if (_match.Ambiguous && _state == Track.Tracking)
                return UncertainJoin();
            if (offset == 0)
            {
                FixedBands provisional = FixedRegionDetector.DetectHorizontal(_lastFrame!, frame);
                int provisionalLeft = Math.Min(Math.Max(_runningLeftBand, provisional.Leading), frame.Width / 3);
                int provisionalRight = Math.Min(Math.Max(_runningRightBand, provisional.Trailing), frame.Width / 3);
                _match = MeasureSeam(frame, true, provisionalLeft, provisionalRight);
                offset = _match.Offset;
            }
            int left = _runningLeftBand;
            int right = _runningRightBand;
            if (offset > 0 && _state == Track.Tracking && _horizontalReviewPos < 0)
            {
                FixedBands refined = FixedRegionDetector.DetectHorizontal(_lastFrame!, frame, offset);
                left = Math.Min(Math.Max(_runningLeftBand, refined.Leading), frame.Width / 3);
                right = Math.Min(Math.Max(_runningRightBand, refined.Trailing), frame.Width / 3);
                if (left != _runningLeftBand || right != _runningRightBand)
                {
                    _match = HorizontalMovement(frame, left, right);
                    if (_match.Offset < 0) return UncertainJoin();
                    offset = _match.Offset;
                    if (_match.Ambiguous) return UncertainJoin();
                }
            }
            _runningLeftBand = left;
            if (right > _runningRightBand && _horizontal.Width > 1)
            {
                int delta = Math.Min(right - _runningRightBand, _horizontal.Width - 1);
                _horizontal.Retract(delta);
                _horizontalCanvas.Retract(delta);
                _horizontalStrip?.Retract(delta);
                _runningRightBand = right;
            }
            if (_state == Track.Tracking && offset > 0)
            {
                AppendHorizontal(frame, columns, offset, left, right);
                if (auto)
                    RecalibrateHorizontal(offset);
            }
            else if (_state == Track.Reviewing)
            {
                ProcessHorizontalReviewing(frame, columns, left, right, auto);
            }
            else
            {
                RelockHorizontal(frame, columns, left, right);
                if (auto && _state != Track.Tracking)
                {
                    _autoMisses++;
                    _notches = Math.Max(1, _notches / 2);
                }
            }

            RememberEdge();
            _lastFrame?.Dispose();
            _lastFrame = frame;
            PushPreview(force: false);
            if (_horizontal.Width >= _horizontalLimit)
            {
                string reason = _horizontalLimit < ScrollingCaptureLimits.AbsoluteMaxLength
                    ? "safe memory limit"
                    : "maximum capture width";
                return Fail($"Reached the {reason} — {_horizontal.Width}px wide");
            }
            return true;
        }

        private void AdoptFirstHorizontalFrame(SD.Bitmap frame, ulong[]? columns = null)
        {
            if (_rust?.Track(frame, horizontal: true) is null) UseManagedCanvas();
            if (!_paneScoped) _firstFrameKeep ??= (SD.Bitmap)frame.Clone();
            columns ??= ImageStitcher.ComputeColumnHashes(frame);
            int count = Math.Min(frame.Width, _horizontalLimit);
            _horizontal.Append(frame, 0, count);
            _horizontalCanvas.Append(columns, 0, count);
            _horizontalStrip?.Append(frame, 0, count);
            _stitchedFrames = 1;
            // Switching axes reuses the initial frame. Wait for its signed
            // match before announcing a direction or refreshing the preview.
            if (_lastFrame is null)
            {
                PushPreview(force: true);
                _status(Progress);
            }
        }

        private void AppendHorizontal(SD.Bitmap frame, ulong[] columns, int offset, int left, int right)
        {
            int newColumns = Math.Min(offset, _horizontalLimit - _horizontal.Width);
            if (newColumns <= 0) return;
            int sourceX = Math.Max(left, frame.Width - right - offset);
            _probeOpposite = false;
            ObserveRails(frame, horizontal: true, offset);
            _horizontal.Append(frame, sourceX, newColumns);
            _horizontalCanvas.Append(columns, sourceX, newColumns);
            _horizontalStrip?.Append(frame, sourceX, newColumns);
            _stitchedFrames++;
            _state = Track.Tracking;
            _horizontalReviewPos = -1;
            _reviewBackward = false;
            _autoMisses = 0;
            if (_scrolledBeforeFrame)
            {
                _methodProducedMovement = true;
                _everMoved = true;
                _noEffectStreak = 0;
            }
            _healSteps = 0;
            SetHint(ScrollHint.None);
            Log.Info($"Scroll horizontal: +{newColumns}px total={_horizontal.Width}px frames={_stitchedFrames}");
            string large = _horizontal.Width >= VeryLargeThreshold ? " — screenshot is very large" : "";
            ReportSeam(offset, large);
        }

        private void RelockHorizontal(SD.Bitmap frame, ulong[] columns, int left, int right)
        {
            var location = _horizontalCanvas.Locate(columns, left, right);
            if (location is { NewColumns: > 0 } overhang)
            {
                Log.Info($"Scroll horizontal: re-locked at column {overhang.Position} (+{overhang.NewColumns}px)");
                AppendHorizontal(frame, columns, overhang.NewColumns, left, right);
            }
            else if (location is not null)
            {
                Log.Info($"Scroll horizontal: reviewing captured column {location.Value.Position}");
                _state = Track.Reviewing;
                _horizontalReviewPos = location.Value.Position;
                SetHint(ScrollHint.AlreadyCaptured);
            }
            else
            {
                _state = Track.Lost;
                _horizontalReviewPos = -1;
                SetHint(ScrollHint.SlowDown);
            }
        }

        private void ProcessHorizontalReviewing(SD.Bitmap frame, ulong[] columns, int left, int right, bool auto)
        {
            int offset = _match.Offset;
            if (offset > 0 && _horizontalReviewPos >= 0)
            {
                _reviewBackward = false;
                _horizontalReviewPos += offset;
                _healSteps = 0;
                if (!TryFinishHorizontalReview(frame, columns, left, right))
                    SetHint(ScrollHint.AlreadyCaptured);
                return;
            }

            if (auto && _horizontalReviewPos >= 0 && _pxPerNotch > 0 && _lastSentNotches > 0)
            {
                _horizontalReviewPos += (int)Math.Round(_pxPerNotch * _lastSentNotches);
                TryFinishHorizontalReview(frame, columns, left, right);
                return;
            }
            RelockHorizontal(frame, columns, left, right);
        }

        private bool TryFinishHorizontalReview(SD.Bitmap frame, ulong[] columns, int left, int right)
        {
            int bodyColumns = columns.Length - left - right;
            int overhang = _horizontalReviewPos + left + bodyColumns - _horizontalCanvas.Width;
            if (overhang < 0) return false;
            if (overhang == 0)
            {
                _state = Track.Tracking;
                _horizontalReviewPos = -1;
                SetHint(ScrollHint.None);
                return true;
            }
            AppendHorizontal(frame, columns, Math.Min(overhang, bodyColumns), left, right);
            _horizontalReviewPos = -1;
            return true;
        }

        // The old trailing chrome becomes leading chrome. Restore it once
        // before turning the canvas around, then exclude the new trailing
        // chrome. Rebuild the profile because gradient energy is directional.
        private void ReverseCanvas(SD.Bitmap frame)
        {
            UseManagedCanvas();
            AttachTrailingBandOnce();
            _reverse = !_reverse;
            _probeOpposite = false;
            _state = Track.Tracking;
            _lastProbe = null;
            frame.RotateFlip(Flip);
            _lastFrame!.RotateFlip(Flip);
            _firstFrameKeep?.RotateFlip(Flip);
            if (_direction == ScrollDirection.Horizontal)
            {
                using var image = _horizontal.Take()!;
                image.RotateFlip(Flip);
                (_runningLeftBand, _runningRightBand) = (_runningRightBand, _runningLeftBand);
                int count = image.Width - _runningRightBand;
                _horizontal.Retract(_horizontal.Width);
                _horizontalCanvas.Retract(_horizontalCanvas.Width);
                _horizontalStrip?.Clear();
                _horizontal.Append(image, 0, count);
                _horizontalCanvas.Append(ImageStitcher.ComputeColumnHashes(image), 0, count);
                _horizontalStrip?.Append(image, 0, count);
            }
            else
            {
                using var image = _stitch.Take()!;
                image.RotateFlip(Flip);
                (_runningHeader, _runningFooter) = (_runningFooter, _runningHeader);
                int count = image.Height - _runningFooter;
                _canvas.Retract(_canvas.Height);
                _strip?.Clear();
                _stitch.Append(image, 0, count);
                _canvas.Append(FrameSignature.Build(image, _verticalLeftMatchInset, _verticalRightMatchInset), 0, count);
                _strip?.Append(image, 0, count);
                _prevSig = FrameSignature.Build(_lastFrame);
                _prevMatchSig = _prevSig;
            }
        }

        private SeamMatch MeasureSeam(SD.Bitmap frame, bool horizontal, int leading, int trailing, bool backward = false)
        {
            int length = horizontal ? frame.Width : frame.Height;
            if (_consensus is null || _consensus.First.Length < length)
                _consensus = new ScrollConsensus.Workspace(length);
            return backward
                ? ScrollConsensus.Measure(frame, _lastFrame!, horizontal, leading, trailing, _consensus)
                : ScrollConsensus.Measure(_lastFrame!, frame, horizontal, leading, trailing, _consensus);
        }

        private SeamMatch HorizontalMovement(SD.Bitmap frame, int left, int right)
        {
            var forward = MeasureSeam(frame, true, left, right);
            if (forward.Offset > 0) return forward;
            var back = MeasureSeam(frame, true, left, right, backward: true);
            if (back.Offset > 0) return back with { Offset = -back.Offset };
            if (forward.Ambiguous || back.Ambiguous) return forward;
            int offset = ScrollMatcher.FindHorizontalOffset(_lastFrame!, frame, left, right);
            return new SeamMatch(offset, 0, 0, false);
        }

        private void RecalibrateHorizontal(int measuredOffset)
        {
            ScrollCalibrationResult calibration = ScrollCalibration.Update(_pxPerNotch,
                measuredOffset, Math.Max(1, _lastSentNotches), _region.Width, _runningLeftBand, _runningRightBand);
            _pxPerNotch = calibration.PixelsPerNotch;
            _notches = calibration.Notches;
        }

        private void ReportSeam(int offset, string warning)
        {
            var seam = _match.Offset == offset ? _match : new SeamMatch(offset, 0, 0, true);
            _controls.Seams.Add(seam);
            _controls.Detected = CurrentHeading;
            _status((seam.Ambiguous ? "Uncertain join  ·  " : "") + Progress + warning);
        }

        private bool UncertainJoin()
        {
            _state = Track.Lost;
            _controls.Seams.Add(_match);
            _status($"Uncertain join  ·  {SizeText}");
            SetHint(ScrollHint.SlowDown);
            return true;
        }

        private bool Fail(string message)
        {
            _status(message);
            return false;
        }

        // ------------------------------------------------------------ pacing / input

        /// <summary>End-of-iteration pacing: injects auto-scroll (cursor permitting) or sleeps
        /// the manual poll. Returns false to end the capture (auto-recovery gave up).</summary>
        private bool Pace(long frameMs)
        {
            bool hasFrame = _direction == ScrollDirection.Horizontal
                ? _horizontal.Width > 0
                : _prevSig is not null;

            bool wantAuto = _autoScroll() && hasFrame;
            // Steer only the input. Keep the original first frame until a real
            // match establishes which way the content moved, including reversals.
            var requested = _controls.Requested;
            if (_direction is null && requested != _lastRequest)
            {
                _lastRequest = requested;
                _autoAxisHorizontal = requested is ScrollHeading.Left or ScrollHeading.Right;
                _probeOpposite = requested is ScrollHeading.Up or ScrollHeading.Left;
                _method = ScrollMethod.WheelInput;
                _noEffectStreak = 0;
                _status(Progress);
            }
            bool active = !wantAuto && _unchangedPolls < IdleThreshold;
            if (active && _controls.AdvanceTime is null)
                _timerResolution ??= Motion.Acquire();
            else
            {
                _timerResolution?.Dispose();
                _timerResolution = null;
            }

            if (wantAuto && !ScrollAutoScrollGate.MayInject(
                    _method == ScrollMethod.WheelInput, _region, _cursor()))
            {
                // Pointer parked outside the region: hold the wheel and say so. Auto-Scroll
                // is not cancelled — moving back over the region resumes on the next tick.
                SetHint(ScrollHint.MoveCursorHere);
                _scrolledBeforeFrame = false;
                return Sleep(ManualPollMs);
            }

            if (_lastHint == ScrollHint.MoveCursorHere)
                SetHint(ScrollHint.None);

            if (wantAuto)
            {
                if (_state == Track.Tracking)
                {
                    if (_notches <= 0)
                    {
                        Log.Info("Scroll: auto-scroll stopped because one notch would leave too little overlap");
                        _status("Stopped — fixed UI leaves too little safe overlap for auto-scroll; continue manually");
                        return false;
                    }
                    SendScrollStep(up: false);
                }
                else
                {
                    // When lost, back up one notch. While reviewing, continue
                    // toward the edge selected by the last manual movement.
                    if (++_healSteps > 12)
                    {
                        Log.Info($"Scroll: auto-recovery gave up after {_healSteps} nudges (state={_state}) at {_stitch.Height}px");
                        _status($"Stopped — couldn't re-sync with the page — {_stitch.Height}px");
                        return false;
                    }
                    bool backward = _state == Track.Lost || _reviewBackward;
                    Log.Info($"Scroll: auto-heal nudge backward={backward} ({_healSteps}/12)");
                    SendScrollStep(up: backward, singleNotch: true);
                }
                _scrolledBeforeFrame = true;
                return true;
            }

            _scrolledBeforeFrame = false;
            int remaining = (active ? ActivePollMs : ManualPollMs) - (int)frameMs;
            return remaining <= 0 || Sleep(remaining);
        }

        /// <summary>Injects one auto-scroll step using the current input-ladder method.
        /// <paramref name="up"/> reverses direction (recovery nudges);
        /// <paramref name="singleNotch"/> forces the gentlest step.</summary>
        private void SendScrollStep(bool up, bool singleNotch = false)
        {
            bool horizontal = HorizontalAxis;
            int notches = singleNotch ? 1 : Math.Min(_notches, _controls.MaxNotches);
            _lastSentNotches = up ? 0 : notches; // dead-reckoning only advances downward
            int sign = horizontal ? 1 : -1;
            if (up) sign = -sign;
            if (_reverse || _probeOpposite) sign = -sign; // the page has to move the other way to reveal more
            int delta = WheelDelta * notches * sign;
            if (_scrollInput is not null)
            {
                _scrollInput(delta, horizontal);
                return;
            }
            var targetPoint = ScrollProbe.ProbePoint(_region, _cursor());
            int centerX = targetPoint.X, centerY = targetPoint.Y;
            switch (_method)
            {
                case ScrollMethod.WheelInput:
                    // Wheel routing follows the cursor, and Pace() only gets here while the
                    // cursor is already inside the region — so the tick lands on the right
                    // window without moving anyone's pointer. (This used to teleport the
                    // cursor to the region centre and back for every step, which made the
                    // pointer twitch for the whole run and left no way to pause.)
                    SendWheelInput(delta, horizontal);
                    break;

                case ScrollMethod.WheelMessage:
                    // Post the wheel message straight to the window under the selected point —
                    // bypasses input routing entirely (no cursor/focus dependence). Chrome,
                    // Edge and Electron handle it on their deepest child (the render widget),
                    // which is exactly what WindowFromPoint returns.
                    IntPtr hwnd = WindowFromPoint(new WinShot.Recording.Point32 { X = centerX, Y = centerY });
                    if (hwnd != IntPtr.Zero)
                    {
                        nuint wParam = (nuint)(((uint)(short)delta) << 16);
                        nint lParam = (centerY << 16) | (centerX & 0xFFFF);
                        PostMessage(hwnd, horizontal ? WM_MOUSEHWHEEL : WM_MOUSEWHEEL, wParam, lParam);
                    }
                    else
                    {
                        SendWheelInput(delta, horizontal); // nothing under the point; best effort
                    }
                    break;

                case ScrollMethod.PageKey:
                    // Last resort, and keyboard input needs focus: bring the window under
                    // the region to the foreground before the key tap (ShareX v15's rescue).
                    // If focus can't be acquired, DON'T type — a stray PageDown landing in
                    // whatever app is focused would scroll/act on the user's other work.
                    IntPtr target = WindowFromPoint(new WinShot.Recording.Point32 { X = centerX, Y = centerY });
                    if (target != IntPtr.Zero)
                    {
                        IntPtr root = GetAncestor(target, GA_ROOT);
                        SetForegroundWindow(root);
                        if (GetForegroundWindow() == root)
                            SendKeyTap(delta > 0 ? VkPrior : VkNext);
                        else
                            Log.Info("Scroll: PageKey skipped — couldn't focus the target window");
                    }
                    break;
            }
        }

        /// <summary>The axis input is being sent along right now: the locked direction, or
        /// the axis auto-discovery is currently probing while direction is still unknown.</summary>
        private bool HorizontalAxis => _direction == ScrollDirection.Horizontal
            || (_direction is null && _autoAxisHorizontal);

        private static SD.Point CursorPoint()
            => GetCursorPos(out var p) ? new SD.Point(p.X, p.Y) : SD.Point.Empty;

        private bool Sleep(int ms)
        {
            try
            {
                if (_controls.AdvanceTime is { } advance) advance(ms);
                else _ct.WaitHandle.WaitOne(ms);
                return true;
            }
            catch (OperationCanceledException)
            {
                return true; // Done clicked — the loop head handles finalize
            }
        }

        private void SetHint(ScrollHint hint)
        {
            // A manual reversal inside the stitch changes where Auto resumes,
            // even though there is no new seam to report yet.
            if (_stitchedFrames > 1 && _state == Track.Reviewing && _controls.Detected != CurrentHeading)
            {
                _controls.Detected = CurrentHeading;
                _status(Progress);
            }
            if (hint == _lastHint) return;
            Log.Info($"Scroll: hint → {hint}");
            _lastHint = hint;
            _hint(hint);
        }

        private void PushPreview(bool force)
        {
            if (_preview is null)
                return;
            if (!force && _previewClock.ElapsedMilliseconds < PreviewThrottleMs)
                return;
            _previewClock.Restart();
            SD.Bitmap? snap = null;
            try
            {
                snap = _direction == ScrollDirection.Horizontal
                    ? _horizontalStrip?.SnapshotWhole()
                    : _strip?.SnapshotWhole();
                snap = Unflip(snap); // the strip is stitched in flipped space on a reverse run
                if (snap is not null)
                    _preview(snap); // callback takes ownership
            }
            catch (Exception ex)
            {
                snap?.Dispose();
                Log.Error("Scrolling capture: live preview failed (non-fatal)", ex);
            }
        }

        private static bool BandHasContent(FrameSignature sig, int band)
        {
            int informative = 0;
            for (int y = sig.Height - band; y < sig.Height; y++)
            {
                if (sig.Energy[y] > 1.5f && ++informative >= 3)
                    return true;
            }
            return false;
        }

        private static bool EscPressed() => (GetAsyncKeyState(VkEscape) & 0x8000) != 0;

        private static void SendWheelInput(int delta, bool horizontal)
        {
            var wheel = WheelPacket(delta, horizontal);
            var input = new INPUT
            {
                type = InputMouse,
                U = new INPUTUNION
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = wheel.Data,
                        dwFlags = wheel.Flags,
                    },
                },
            };
            SendInput(1, new[] { input }, Marshal.SizeOf<INPUT>());
        }

        private static void SendKeyTap(ushort vk)
        {
            var inputs = new[]
            {
                new INPUT { type = InputKeyboard, U = new INPUTUNION { ki = new KEYBDINPUT { wVk = vk } } },
                new INPUT { type = InputKeyboard, U = new INPUTUNION { ki = new KEYBDINPUT { wVk = vk, dwFlags = KeyEventFKeyUp } } },
            };
            SendInput(2, inputs, Marshal.SizeOf<INPUT>());
        }
    }

    // =====================================================================
    //  Amortized stitch buffer (audit: AppendBelow re-copied the whole stitch
    //  on every frame — O(n²) over a capture; this grows in chunks instead)
    // =====================================================================

    // A new buffer is owned by the caller only once the copy has succeeded.
    private static SD.Bitmap CreateBuffer(int width, int height, Action<SD.Bitmap> initialize)
    {
        var bitmap = new SD.Bitmap(width, height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        try
        {
            initialize(bitmap);
            return bitmap;
        }
        catch
        {
            bitmap.Dispose();
            throw;
        }
    }

    // Growing a single bitmap copies the entire capture during a flick.
    // Keep independent blocks and flatten only at finish or reversal.
    private sealed class StitchBuffer(int width, int maxHeight) : IDisposable
    {
        private readonly List<SD.Bitmap> _blocks = new();
        private readonly int _blockRows = Math.Clamp(2 * 1024 * 1024 / width, 1, 1024);
        public int Height { get; private set; }

        public void Append(SD.Bitmap frame, int srcY, int rows, int heal = 0)
        {
            rows = Math.Min(rows, maxHeight - Height);
            if (rows <= 0) return;
            Write(frame, srcY - heal, rows + heal, Height - heal);
            Height += rows;
        }

        public void Retract(int rows) => Height = Math.Max(0, Height - rows);

        public void Overwrite(SD.Bitmap frame, int srcY, int rows, int destY)
        {
            if (rows <= 0 || destY < 0 || destY + rows > Height) return;
            Write(frame, srcY, rows, destY);
        }

        private void Write(SD.Bitmap frame, int srcY, int rows, int destY)
        {
            while (rows > 0)
            {
                int index = destY / _blockRows;
                int localY = destY % _blockRows;
                if (index == _blocks.Count)
                {
                    int capacity = Math.Min(_blockRows, maxHeight - index * _blockRows);
                    _blocks.Add(new SD.Bitmap(width, capacity, System.Drawing.Imaging.PixelFormat.Format32bppArgb));
                }
                int count = Math.Min(rows, _blocks[index].Height - localY);
                ImageStitcher.CopyRowsInto(frame, srcY, count, _blocks[index], localY);
                destY += count;
                srcY += count;
                rows -= count;
            }
        }

        public SD.Bitmap? Take()
        {
            if (Height == 0) return null;
            if (_blocks.Count == 1 && _blocks[0].Height == Height)
            {
                var exact = _blocks[0];
                _blocks.Clear();
                Height = 0;
                return exact;
            }
            var image = CreateBuffer(width, Height, dest =>
            {
                for (int y = 0; y < Height; y += _blockRows)
                    ImageStitcher.CopyRowsInto(_blocks[y / _blockRows], 0, Math.Min(_blockRows, Height - y), dest, y);
            });
            Dispose();
            return image;
        }

        public void Dispose()
        {
            foreach (var block in _blocks) block.Dispose();
            _blocks.Clear();
            Height = 0;
        }
    }

    private readonly record struct HorizontalLocation(int Position, int NewColumns);

    /// <summary>Exact column profile of the complete horizontal canvas. Tail-overlap matches
    /// are preferred so a fast forward step can append; otherwise a full in-canvas match
    /// identifies reverse/review movement without duplicating pixels.</summary>
    private sealed class HorizontalCanvasProfile
    {
        private const int MinimumOverlap = 24;
        private readonly List<ulong> _columns = new();

        public int Width => _columns.Count;

        public void Append(ulong[] source, int sourceX, int count)
        {
            int end = Math.Min(source.Length, sourceX + count);
            for (int x = Math.Max(0, sourceX); x < end; x++)
                _columns.Add(source[x]);
        }

        public void Retract(int columns)
        {
            int remove = Math.Min(Math.Max(0, columns), _columns.Count);
            if (remove > 0)
                _columns.RemoveRange(_columns.Count - remove, remove);
        }

        public HorizontalLocation? Locate(ulong[] frame, int leftBand, int rightBand)
        {
            int bodyLength = frame.Length - leftBand - rightBand;
            if (bodyLength < MinimumOverlap || Width < MinimumOverlap)
                return null;

            // First seek an overlap at the right edge. This is the only kind of match that
            // can safely extend the image after a missed intermediate frame.
            int firstTail = Math.Max(0, Width - leftBand - bodyLength + 1);
            HorizontalLocation? tail = null;
            int bestTailOverlap = 0;
            for (int position = firstTail; position + leftBand <= Width - MinimumOverlap; position++)
            {
                int overlap = Width - (position + leftBand);
                if (overlap <= bestTailOverlap || overlap > bodyLength ||
                    !Matches(frame, leftBand, position + leftBand, overlap)) continue;
                tail = new HorizontalLocation(position, bodyLength - overlap);
                bestTailOverlap = overlap;
            }
            if (tail is not null)
                return tail;

            // Otherwise the frame is wholly inside captured content. Search from the newest
            // edge backwards so repeated spreadsheet bands do not jump to an older copy.
            int latest = Width - leftBand - bodyLength;
            for (int position = latest; position >= 0; position--)
            {
                if (Matches(frame, leftBand, position + leftBand, bodyLength))
                    return new HorizontalLocation(position, 0);
            }
            return null;
        }

        private bool Matches(ulong[] frame, int frameX, int canvasX, int count)
        {
            if (frameX < 0 || canvasX < 0 || count < MinimumOverlap ||
                canvasX + count > Width || frameX + count > frame.Length)
                return false;
            for (int x = 0; x < count; x++)
            {
                if (_columns[canvasX + x] != frame[frameX + x])
                    return false;
            }
            return true;
        }
    }

    /// <summary>Chunk-growing horizontal bitmap buffer. Growth is geometric, so a capture
    /// copies its existing canvas O(log n) times rather than once for every frame.</summary>
    internal sealed class HorizontalStitchBuffer : IDisposable
    {
        private SD.Bitmap? _buffer;
        private readonly int _height;
        private readonly int _maxWidth;

        public int Width { get; private set; }
        internal int GrowthCount { get; private set; }

        public HorizontalStitchBuffer(int height, int maxWidth)
        {
            _height = height;
            _maxWidth = maxWidth;
        }

        public void Append(SD.Bitmap frame, int sourceX, int columns)
        {
            columns = Math.Min(columns, _maxWidth - Width);
            if (columns <= 0) return;
            EnsureCapacity(Width + columns);
            ImageStitcher.CopyColumnsInto(frame, sourceX, columns, _buffer!, Width);
            Width += columns;
        }

        public void Retract(int columns) => Width = Math.Max(0, Width - columns);

        public SD.Bitmap? Take()
        {
            if (_buffer is null || Width == 0) return null;
            if (_buffer.Width == Width)
            {
                var exact = _buffer;
                _buffer = null;
                return exact;
            }
            var trimmed = CreateBuffer(Width, _height, dest =>
                ImageStitcher.CopyColumnsInto(_buffer, 0, Width, dest, 0));
            _buffer.Dispose();
            _buffer = null;
            return trimmed;
        }

        public void Dispose()
        {
            _buffer?.Dispose();
            _buffer = null;
        }

        private void EnsureCapacity(int columns)
        {
            if (_buffer is not null && columns <= _buffer.Width) return;
            int growth = _buffer is null ? 2048 : checked(_buffer.Width * 2);
            int capacity = Math.Min(_maxWidth, Math.Max(columns, growth));
            var grown = CreateBuffer(capacity, _height, grown =>
            {
                if (_buffer is not null)
                {
                    ImageStitcher.CopyColumnsInto(_buffer, 0, Width, grown, 0);
                }
            });
            _buffer?.Dispose();
            _buffer = grown;
            GrowthCount++;
        }
    }

    /// <summary>Incremental low-resolution horizontal preview; appended columns are scaled
    /// once, avoiding repeated downscales of the full growing capture.</summary>
    private sealed class HorizontalPreviewStrip : IDisposable
    {
        private const int MaxPreviewWidth = 204;
        private const int MaxPreviewHeight = 280;
        private readonly int _height;
        private readonly double _scale;
        private SD.Bitmap? _strip;
        private int _used;

        public HorizontalPreviewStrip(int regionHeight)
        {
            _height = Math.Min(MaxPreviewHeight, regionHeight);
            _scale = _height / (double)regionHeight;
        }

        public void Append(SD.Bitmap frame, int sourceX, int columns)
        {
            if (columns <= 0) return;
            int scaled = Math.Max(1, (int)Math.Round(columns * _scale));
            EnsureCapacity(_used + scaled);
            using var graphics = SD.Graphics.FromImage(_strip!);
            graphics.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
            graphics.DrawImage(frame,
                new SD.Rectangle(_used, 0, scaled, _height),
                new SD.Rectangle(sourceX, 0, columns, frame.Height),
                SD.GraphicsUnit.Pixel);
            _used += scaled;
        }

        public void Retract(int sourceColumns)
        {
            int scaled = Math.Max(1, (int)Math.Round(sourceColumns * _scale));
            _used = Math.Max(0, _used - scaled);
        }

        public void Clear() => _used = 0;

        public SD.Bitmap? SnapshotWhole()
        {
            if (_strip is null || _used == 0) return null;
            double scale = Math.Min(1.0, MaxPreviewWidth / (double)_used);
            int width = Math.Max(1, (int)Math.Round(_used * scale));
            int height = Math.Max(1, (int)Math.Round(_height * scale));
            var snapshot = CreateBuffer(width, height, snapshot =>
            {
                using var graphics = SD.Graphics.FromImage(snapshot);
                graphics.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
                graphics.DrawImage(_strip,
                    new SD.Rectangle(0, 0, width, height),
                    new SD.Rectangle(0, 0, _used, _height),
                    SD.GraphicsUnit.Pixel);
            });
            return snapshot;
        }

        public void Dispose()
        {
            _strip?.Dispose();
            _strip = null;
        }

        private void EnsureCapacity(int columns)
        {
            if (_strip is not null && columns <= _strip.Width) return;
            int capacity = Math.Max(columns, (_strip?.Width ?? 1024) * 2);
            var grown = CreateBuffer(capacity, _height, grown =>
            {
                if (_strip is not null)
                {
                    using var graphics = SD.Graphics.FromImage(grown);
                    graphics.DrawImage(_strip,
                        new SD.Rectangle(0, 0, _used, _height),
                        new SD.Rectangle(0, 0, _used, _height),
                        SD.GraphicsUnit.Pixel);
                    _strip.Dispose();
                }
            });
            _strip = grown;
        }
    }

    // =====================================================================
    //  Incremental preview strip (audit: downscaling the whole growing stitch
    //  per refresh stalled the capture thread; this scales only appended rows)
    // =====================================================================

    private sealed class PreviewStrip : IDisposable
    {
        private const int MaxStripWidth = 204;
        private const int WindowHeight = 280;

        private SD.Bitmap? _strip;
        private readonly int _width;
        private readonly double _scale;
        private int _used;

        public PreviewStrip(int regionWidth)
        {
            _width = Math.Min(MaxStripWidth, regionWidth); // never upscale a narrow region
            _scale = _width / (double)regionWidth;
        }

        public void Append(SD.Bitmap frame, int srcY, int rows)
        {
            if (rows <= 0) return;
            int scaled = Math.Max(1, (int)Math.Round(rows * _scale));
            EnsureCapacity(_used + scaled);
            using var g = SD.Graphics.FromImage(_strip!);
            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
            g.DrawImage(frame,
                new SD.Rectangle(0, _used, _width, scaled),
                new SD.Rectangle(0, srcY, frame.Width, rows),
                SD.GraphicsUnit.Pixel);
            _used += scaled;
        }

        public void Retract(int sourceRows)
        {
            int scaled = Math.Max(1, (int)Math.Round(sourceRows * _scale));
            _used = Math.Max(0, _used - scaled);
        }

        public void Clear() => _used = 0;

        /// <summary>The WHOLE growing capture, downscaled to fit the preview box — CleanShot
        /// shows the entire stitched image shrinking as it grows, and that overview (not just
        /// the newest edge) is what tells the user whether the capture is keeping up.</summary>
        public SD.Bitmap? SnapshotWhole()
        {
            if (_strip is null || _used == 0)
                return null;
            double s = Math.Min(1.0, WindowHeight / (double)_used);
            int w = Math.Max(1, (int)Math.Round(_width * s));
            int h = Math.Max(1, (int)Math.Round(_used * s));
            var snap = CreateBuffer(w, h, snap =>
            {
                using var g = SD.Graphics.FromImage(snap);
                g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.Bilinear;
                g.DrawImage(_strip,
                    new SD.Rectangle(0, 0, w, h),
                    new SD.Rectangle(0, 0, _width, _used),
                    SD.GraphicsUnit.Pixel);
            });
            return snap;
        }

        public void Dispose()
        {
            _strip?.Dispose();
            _strip = null;
        }

        private void EnsureCapacity(int rows)
        {
            if (_strip is not null && rows <= _strip.Height)
                return;
            int cap = Math.Max(rows, (_strip?.Height ?? 1024) * 2);
            var grown = CreateBuffer(_width, cap, grown =>
            {
                if (_strip is not null)
                {
                    using var g = SD.Graphics.FromImage(grown);
                    g.DrawImage(_strip, new SD.Rectangle(0, 0, _width, _used),
                        new SD.Rectangle(0, 0, _width, _used), SD.GraphicsUnit.Pixel);
                    _strip.Dispose();
                }
            });
            _strip = grown;
        }
    }

    // =====================================================================
    //  Win32
    // =====================================================================

    private const int VkEscape = 0x1B;
    private const ushort VkNext = 0x22;  // PageDown
    private const ushort VkPrior = 0x21; // PageUp
    private const uint InputMouse = 0;
    private const uint InputKeyboard = 1;
    internal static (uint Flags, uint Data) WheelPacket(int delta, bool horizontal) =>
        (horizontal ? MouseEventFHWheel : MouseEventFWheel, unchecked((uint)delta));

    private const uint MouseEventFWheel = 0x0800;
    private const uint MouseEventFHWheel = 0x1000;
    private const uint KeyEventFKeyUp = 0x0002;
    private const uint WM_MOUSEWHEEL = 0x020A;
    private const uint WM_MOUSEHWHEEL = 0x020E;

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct INPUTUNION
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public INPUTUNION U;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out WinShot.Recording.Point32 lpPoint);

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int vKey);

    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(WinShot.Recording.Point32 point);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool PostMessage(IntPtr hWnd, uint msg, nuint wParam, nint lParam);

    private const uint GA_ROOT = 2;

    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
}
