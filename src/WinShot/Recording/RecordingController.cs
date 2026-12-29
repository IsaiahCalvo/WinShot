using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Threading;
using System.IO;
using System.Collections.Specialized;
using WinShot.Capture;
using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Recording;

/// <summary>
/// Drives the screen-recording flow: options chooser → region pick → optional
/// countdown → MP4 or GIF (timer + streaming encoder),
/// with optional click-highlight and keystroke overlays, pause/resume, then
/// save folder, history, and a completion toast with Open/Reveal/Edit.
/// Construct and call on the UI thread.
/// </summary>
public sealed class RecordingController
{
    private const int OverlayDismissDelayMs = 80;

    private readonly SettingsService _settings;
    private readonly HistoryService _history;
    private readonly Dispatcher _dispatcher;

    private volatile bool _shutdown;
    private bool _flowActive;   // chooser/selector currently open
    private bool _stopping;     // stop requested, finalization in flight
    private bool _discard;      // cancel pressed: throw the file away
    private bool _restarting;   // stop requested as part of a restart
    private bool _paused;
    private string? _restartBackup; // recoverable until the next take has finalized successfully
    private bool _isGif;
    private bool _desktopIconsHidden; // we hid the desktop icons; restore them on teardown
    private bool _notificationsSilenced; // we turned notification banners off; restore on teardown
    private NativeScreenRecorder? _recorder;
    private GifRecorder? _gifRecorder;
    private FastRecordingControlBar? _bar;
    private IRecordingOverlay? _clickOverlay;
    private IRecordingOverlay? _keyOverlay;
    private FastRecordingDimOverlay? _dimOverlay;
    private readonly Stopwatch _sessionElapsed = new();
    private DispatcherTimer? _trayTimer;
    private bool _elapsedEnabled;
    private string? _tempPath;
    // Cached region + chosen options so Restart can re-run capture without
    // re-showing the options/region/countdown dialogs.
    private CaptureParameters? _lastCapture;

    private sealed record CaptureParameters(
        SD.Rectangle ScreenRect,
        SD.Rectangle[]? SourceDisplays,
        bool IsGif,
        bool RecordMicrophone,
        bool RecordSystemAudio,
        bool CaptureCursor,
        bool ShowClickHighlights,
        bool ShowKeystrokes,
        KeystrokeOverlayOptions KeystrokeOptions,
        bool HideCursorWhenTyping,
        string WebcamPosition,
        int WebcamSizePercent,
        string? WebcamDeviceName,
        string? MicrophoneDeviceName,
        int RecordingFps,
        int VideoQuality,
        int GifFps,
        bool ShowControls,
        bool ShowTimer,
        bool DimScreen,
        bool ScaleHiDpiVideo,
        string MaxResolution,
        bool RecordAudioMono,
        int GifQuality,
        string GifSize,
        bool OptimizeGifs);

    public RecordingController(SettingsService settings, HistoryService history)
    {
        _settings = settings;
        _history = history;
        _dispatcher = Dispatcher.CurrentDispatcher;
    }

    public bool IsRecording { get; private set; }

    /// <summary>The current strict WinShot temp path, exposed only so startup
    /// recovery can always exclude it from orphan discovery.</summary>
    internal string? ActiveTempPath => _tempPath;

    /// <summary>Recovery UI must not compete with the chooser, recorder, stop,
    /// or finalization path.</summary>
    internal bool BlocksStartupRecovery =>
        _flowActive || IsRecording || _stopping || _tempPath is not null;

    /// <summary>True while the recording chooser/selector UI is open (NOT while merely
    /// recording — screenshots during a recording are fine). Capture flows check this so
    /// two full-screen selectors never stack and z-order-fight each other.</summary>
    public bool SelectionUiActive => _flowActive;

    public event Action<TimeSpan?>? RecordingElapsedChanged;

    /// <summary>Raised whenever a take starts or ends. Separate from the elapsed event, which
    /// only fires while "Display recording time" is on — the tray icon has to say a recording
    /// is live regardless of whether the user asked for a clock.</summary>
    public event Action<bool>? RecordingActiveChanged;

    public void Shutdown()
    {
        if (_shutdown) return;
        _shutdown = true;
        RestoreDesktopIcons();
        RestoreNotifications();
        StopElapsedTimer();
        CloseOverlays();
        CloseDimOverlay();
        bool pendingRestart = _restarting;
        _restarting = false; // never spin up a fresh recording while tearing down
        try
        {
            // The GIF recorder is stopped unconditionally below; only the MP4
            // recorder needs an explicit stop here.
            if (!_isGif)
                _recorder?.Stop();
        }
        catch (Exception ex)
        {
            Log.Error("Failed to stop recording during shutdown", ex);
        }

        DisposeRecorder();
        if (_gifRecorder is not null)
        {
            try { _gifRecorder.Stop(); }
            catch (Exception ex) { Log.Error("Failed to stop GIF recording during shutdown", ex); }
            _gifRecorder = null;
        }

        // A keep-stop may be mid-finalization (its dispatcher continuation dies with the
        // app): the temp file is that recording's ONLY copy, and startup recovery restores
        // it next launch. Only delete when the user never asked to keep it.
        CloseBar();
        if (_stopping && (!_discard || pendingRestart))
            Log.Info($"Exiting during recording finalization; keeping {_tempPath} for startup recovery");
        else
            TryDelete(_tempPath);
        EndSession();
    }

    /// <summary>Hotkey/tray entry point: starts the recording flow, or stops the active recording.</summary>
    /// <summary>Stops and saves the running take. For the tray's stop-square icon, which is an
    /// affordance and has to do what it shows.</summary>
    public void RequestStop()
    {
        if (IsRecording)
            StopRecording(discard: false);
    }

    public void ToggleFlow() => ToggleFlow(pickDisplay: false, selectedVirtualRegion: null);

    public void ToggleFlowWithRegion(SD.Rectangle selectedVirtualRegion) =>
        ToggleFlow(pickDisplay: false, selectedVirtualRegion);

    public void ToggleDisplayFlow() => ToggleFlow(pickDisplay: true, selectedVirtualRegion: null);

    private async void ToggleFlow(bool pickDisplay, SD.Rectangle? selectedVirtualRegion)
    {
        try { await ToggleFlowAsync(pickDisplay, selectedVirtualRegion); }
        catch (Exception ex) { Log.Error("Recording toggle failed", ex); }
    }

    private async Task ToggleFlowAsync(bool pickDisplay, SD.Rectangle? selectedVirtualRegion)
    {
        if (_shutdown) return;
        if (IsRecording)
        {
            StopRecording(discard: false);
            return;
        }
        if (_flowActive) return;
        _flowActive = true;
        try
        {
            await StartFlowAsync(pickDisplay, selectedVirtualRegion);
        }
        catch (Exception ex)
        {
            Log.Error("Failed to start recording", ex);
            CleanupAfterFailure();
        }
        finally
        {
            _flowActive = false;
        }
    }

    /// <summary>
    /// Region first, options second. The selector opens straight away — with the remembered or
    /// pre-picked region already pending where there is one — and the two-card HUD anchored to
    /// that selection carries the toggles and the two record actions. Everything the HUD does
    /// not show (frame rates, quality, devices, countdown) is a persisted setting and stays in
    /// Settings, which is where the old fifteen-row modal was reading it from anyway.
    ///
    /// Picking whole displays keeps the modal: there is no selection to anchor a HUD to.
    /// </summary>
    private async Task StartFlowAsync(bool pickDisplay, SD.Rectangle? selectedVirtualRegion)
    {
        Settings s = _settings.Current;

        if (pickDisplay)
        {
            await StartDisplayFlowAsync(s);
            return;
        }

        // A remembered or All-in-One region opens the HUD already framed rather than skipping
        // straight past the options.
        SD.Rectangle? initialSelection = null;
        if (RecordingAreaMemory.TryResolve(
                selectedVirtualRegion,
                s.RememberLastSelection,
                s.LastRecordingRegion,
                CaptureService.VirtualScreen,
                out RecordingRegionSelection remembered) &&
            remembered.IsUsable)
        {
            initialSelection = remembered.ScreenRect;
            Log.Info(selectedVirtualRegion is not null
                ? "Opening the recording HUD on the area selected in All-in-One"
                : "Opening the recording HUD on the remembered recording area");
        }

        RecordingHudChoice choice;
        SD.Rectangle region;
        var selector = FastRegionSelectorDialog.Rent(
            () => Task.FromResult(WindowEnumerator.GetTopLevelWindows()),
            settings: null);
        PerfLog.TrackFirstShown(selector, "record selector");
        try
        {
            // Same feel as screenshot area capture: hover snaps to windows/elements, click
            // takes the snap, click-drag draws a marquee — but a click frames the take rather
            // than starting it, because the HUD still has to be answered.
            WF.DialogResult result = await selector.ShowAsync(
                elementHover: true,
                hint: "Drag to record part of the screen, or click a window to record it.",
                recordingHud: RecordingHudToggles.FromSettings(s),
                initialSelection: initialSelection,
                recordingSettings: s);
            if (_shutdown || result != WF.DialogResult.OK ||
                selector.SelectedRegionPx is not SD.Rectangle selected ||
                selector.RecordingChoice is not RecordingHudChoice picked)
            {
                return;
            }
            region = selected;
            choice = picked;
        }
        finally
        {
            FastRegionSelectorDialog.Return(selector);
        }

        // Remember the HUD's answers as the new defaults. Deliberately no Save() here — the
        // orchestrating app persists settings (Save re-registers hotkeys).
        s.RecordAudio = choice.Toggles.Microphone;
        s.RecordSystemAudio = choice.Toggles.SystemAudio;
        s.ShowClickHighlights = choice.Toggles.Clicks;
        s.ShowKeystrokes = choice.Toggles.Keystrokes;
        s.SetWebcamOverlayPosition(
            WebcamPositionFor(choice.Toggles.Webcam, s.WebcamOverlayPosition, s.WebcamOverlayCorner));

        RecordingRegionSelection selection =
            RecordingRegionSelection.FromVirtualSelection(region, CaptureService.VirtualScreen);
        await BeginTakeAsync(s, selection, sourceDisplays: null, choice.IsGif, choice.Toggles);
    }

    /// <summary>
    /// Whole-display recording: the region-first HUD has nothing to anchor to, so this keeps
    /// the options modal as the fallback the sweep called for.
    /// </summary>
    private async Task StartDisplayFlowAsync(Settings s)
    {
        SD.Rectangle[]? displays = FastDisplayPickerDialog.ChooseDisplays(forRecording: true);
        if (displays is null || displays.Length == 0 || _shutdown) return;
        SD.Rectangle displayBounds = RecordingRegionSelection.FromDisplays(displays).ScreenRect;
        var dialog = FastRecordingOptionsDialog.Create(s);
        dialog.SetDisplayBounds(displayBounds);
        using var setupOverlay = new RecordingSetupOverlay(displayBounds, dialog.Selection.ScreenRect);
        Action<SD.Rectangle, double?> syncToOverlay = (rect, ratio) => setupOverlay.UpdateFromDialog(rect, ratio);
        dialog.PreviewRegionChanged += syncToOverlay;
        setupOverlay.EditedRegionChanged += dialog.SetEditedRegion;
        setupOverlay.StartRecordingRequested += dialog.ConfirmStartRecording;
        RecordingRegionSelection selection;
        PerfLog.TrackFirstShown(dialog, "record options");
        bool isGif;
        RecordingHudToggles toggles;
        try
        {
            setupOverlay.Show();
            if (await dialog.ShowAsync() != WF.DialogResult.OK || _shutdown)
                return;

            selection = dialog.Selection;
            isGif = dialog.IsGif;
            toggles = new RecordingHudToggles(
                dialog.RecordMicrophone,
                dialog.RecordSystemAudio,
                !string.Equals(dialog.WebcamPosition, RecordingOptions.WebcamOff, StringComparison.Ordinal),
                dialog.ShowClickHighlights,
                dialog.ShowKeystrokes);

            s.RecordAudio = dialog.RecordMicrophone;
            s.RecordSystemAudio = dialog.RecordSystemAudio;
            s.CaptureCursor = dialog.CaptureCursor;
            s.ShowClickHighlights = dialog.ShowClickHighlights;
            s.ShowKeystrokes = dialog.ShowKeystrokes;
            s.RecordingCountdownSeconds = dialog.CountdownSeconds;
            s.SetWebcamOverlayPosition(dialog.WebcamPosition);
            s.WebcamOverlaySizePercent = dialog.WebcamSizePercent;
            s.RecordingFps = dialog.RecordingFps;
            s.GifFps = dialog.GifFps;
            // The modal is the only surface with live device pickers, so its picks become the
            // persisted ones the region-first flow reads.
            s.RecordingMicrophoneDevice = dialog.MicrophoneDeviceName ?? "";
            s.RecordingWebcamDevice = dialog.WebcamDeviceName ?? "";
            s.RecordingVideoQuality = RecordingOptions.ClampVideoQuality(dialog.VideoQuality);
        }
        finally
        {
            dialog.PreviewRegionChanged -= syncToOverlay;
            setupOverlay.EditedRegionChanged -= dialog.SetEditedRegion;
            setupOverlay.StartRecordingRequested -= dialog.ConfirmStartRecording;
            setupOverlay.Dispose();
            FastRecordingOptionsDialog.Return(dialog);
        }

        await BeginTakeAsync(
            s,
            selection,
            displays,
            isGif,
            toggles);
    }

    /// <summary>Everything both entry points share: the countdown, the region bookkeeping, and
    /// building the capture parameters out of settings plus the chosen toggles.</summary>
    private async Task BeginTakeAsync(
        Settings s,
        RecordingRegionSelection selection,
        SD.Rectangle[]? sourceDisplays,
        bool isGif,
        RecordingHudToggles toggles)
    {
        await Task.Delay(OverlayDismissDelayMs);
        if (_shutdown) return;

        // H.264 needs even dimensions; region selections also need the virtual
        // desktop origin shifted into physical screen coordinates.
        SD.Rectangle screenRect = selection.ScreenRect;
        if (!selection.IsUsable)
        {
            Log.Error($"Recording region too small after rounding: {screenRect}");
            // Every other way a take can fail says so. This one used to close the overlay and
            // do nothing at all, which is indistinguishable from the hotkey not firing.
            App.Toast(
                "Nothing to record",
                "That selection is too small. Drag a larger area and try again.",
                severity: ToastSeverity.Error);
            return;
        }

        if (s.RememberLastSelection)
            s.LastRecordingRegion = PreviousRegion.Format(screenRect);

        int countdownSeconds = RecordingOptions.ClampCountdownSeconds(s.RecordingCountdownSeconds);
        if (countdownSeconds > 0)
        {
            using var countdown = new FastRecordingCountdownWindow(countdownSeconds, screenRect);
            PerfLog.TrackFirstShown(countdown, "record countdown");
            if (countdown.ShowDialog() != WF.DialogResult.OK) return;
        }

        RecordingSessionUiOptions sessionUi = RecordingSessionUiOptions.FromSettings(s);
        var parameters = new CaptureParameters(
            screenRect,
            sourceDisplays,
            isGif,
            toggles.Microphone,
            toggles.SystemAudio,
            s.CaptureCursor,
            toggles.Clicks,
            toggles.Keystrokes,
            KeystrokeOverlayOptions.FromSettings(s) with { Render = toggles.Keystrokes },
            s.HideCursorWhenTyping,
            WebcamPositionFor(toggles.Webcam, s.WebcamOverlayPosition, s.WebcamOverlayCorner),
            s.WebcamOverlaySizePercent,
            WebcamDeviceName: NullIfBlank(s.RecordingWebcamDevice),
            MicrophoneDeviceName: NullIfBlank(s.RecordingMicrophoneDevice),
            s.RecordingFps,
            RecordingOptions.ClampVideoQuality(s.RecordingVideoQuality),
            s.GifFps,
            sessionUi.ShowControls,
            sessionUi.ShowTimer,
            sessionUi.DimScreen,
            s.ScaleHiDpiVideo,
            s.RecordingMaxResolution,
            s.RecordAudioMono,
            s.GifQuality,
            s.GifSize,
            s.OptimizeGifs);

        StartCapture(parameters, trackBarPerf: true);
    }

    /// <summary>A blank device name means "whatever the system picks", which is what the
    /// recorder wants as null.</summary>
    private static string? NullIfBlank(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : value.Trim();

    /// <summary>
    /// The HUD's webcam cell is a plain on/off, so turning it on restores whatever corner was
    /// last chosen and falls back to the default corner the first time. The corner comes from
    /// <see cref="Settings.WebcamOverlayCorner"/>, not from the position — the position is
    /// "off" exactly when this needs the memory, which is what used to lose it.
    /// </summary>
    internal static string WebcamPositionFor(
        bool enabled, string? storedPosition, string? rememberedCorner)
    {
        if (!enabled)
            return RecordingOptions.WebcamOff;

        string stored = RecordingOptions.NormalizeWebcamPosition(storedPosition);
        return string.Equals(stored, RecordingOptions.WebcamOff, StringComparison.Ordinal)
            ? RecordingOptions.RememberedWebcamCorner(null, rememberedCorner)
            : stored;
    }

    /// <summary>
    /// Brings up the overlays, recorder, and control bar for the given parameters.
    /// Shared by the initial flow and Restart, so it must not show any dialogs.
    /// </summary>
    private void StartCapture(CaptureParameters p, bool trackBarPerf)
    {
        if (_shutdown || IsRecording) return;
        _lastCapture = p;
        _isGif = p.IsGif;
        _discard = false;
        _stopping = false;
        _restarting = false;
        _paused = false;
        SD.Rectangle screenRect = p.ScreenRect;
        string tempDir = Path.Combine(Path.GetTempPath(), "WinShot");
        Directory.CreateDirectory(tempDir);
        _tempPath = Path.Combine(tempDir, $"recording-{Guid.NewGuid():N}.{(_isGif ? "gif" : "mp4")}");

        // Honor the "hide desktop icons during capture" preference. Restored on
        // stop/cancel/restart/failure via RestoreDesktopIcons().
        if (_settings.Current.HideDesktopIconsDuringCapture && DesktopIcons.Visible)
        {
            try
            {
                DesktopIcons.Hide();
                _desktopIconsHidden = true;
            }
            catch (Exception ex)
            {
                Log.Error("Failed to hide desktop icons for recording", ex);
                _desktopIconsHidden = false;
            }
        }

        // Same save/restore shape: a toast banner landing mid-take is exactly what this
        // setting exists to prevent, and the absence of the banner IS the whole feature.
        if (_settings.Current.DoNotDisturbWhileRecording)
        {
            _notificationsSilenced = true;
            FocusAssist.Suppress();
        }

        // Overlays go up before capture starts so the first frames already
        // have them. Both are click-through and intentionally visible to the
        // capture (rings/pills belong in the output).
        // The keystroke overlay is also the only thing in the app that knows when typing is
        // happening, so "hide the cursor while typing" starts it in render-off mode even when
        // the pill itself is turned off.
        // CaptureCursor is part of the condition because it is part of the subscription below:
        // without it nothing consumes TypingChanged, and the hook would be a WH_KEYBOARD_LL on
        // every keystroke of the take for no effect at all.
        bool needsKeyHook = p.ShowKeystrokes || (p.HideCursorWhenTyping && p.CaptureCursor);
        var overlays = RecordingOverlayStartup.Start(
            p.ShowClickHighlights,
            needsKeyHook,
            () => new FastClickHighlightOverlayWindow(screenRect),
            () =>
            {
                var overlay = new FastKeystrokeOverlayWindow(screenRect, p.KeystrokeOptions);
                if (p.HideCursorWhenTyping && p.CaptureCursor)
                    overlay.TypingChanged += OnTypingChanged;
                return overlay;
            },
            Log.Error);
        _clickOverlay = overlays.ClickOverlay;
        _keyOverlay = overlays.KeyOverlay;

        try
        {
            if (_isGif)
                StartGif(screenRect, p.CaptureCursor, p.GifFps, p.GifSize, p.GifQuality, p.OptimizeGifs);
            else
                StartMp4(p);
        }
        catch
        {
            // Make sure icons and notifications come back even if the recorder failed to start.
            RestoreDesktopIcons();
            RestoreNotifications();
            CloseOverlays();
            throw;
        }

        // Always one or the other: with dimming off the region used to have no on-screen
        // marker at all, so nothing said what was being recorded.
        _dimOverlay = new FastRecordingDimOverlay(screenRect, p.DimScreen);
        _dimOverlay.Show();

        if (p.ShowControls)
        {
            _bar = new FastRecordingControlBar(screenRect, p.ShowTimer, _settings.Current.HotkeyRecord, _settings);
            _bar.StopRequested += () => StopRecording(discard: false);
            _bar.CancelRequested += () => ConfirmEndTake(restart: false);
            _bar.PauseRequested += PauseRecording;
            _bar.ResumeRequested += ResumeRecording;
            _bar.RestartRequested += () => ConfirmEndTake(restart: true);
            if (trackBarPerf)
                PerfLog.TrackFirstShown(_bar, "record control bar");
            // Set affinity before the first visible paint. If the OS cannot
            // exclude this window, the tray and stop hotkey remain available.
            if (SetWindowDisplayAffinity(_bar.Handle, 0x11) &&
                GetWindowDisplayAffinity(_bar.Handle, out uint affinity) && affinity == 0x11)
                _bar.Show();
            else
            {
                Log.Info("Recording controls hidden because Windows cannot exclude them from capture.");
                CloseBar();
            }
        }

        StartElapsedTimer(p.ShowTimer);

        IsRecording = true;
        NotifyTray(RecordingActiveChanged, true);
        Log.Info($"Recording started ({(_isGif ? "GIF" : "MP4")}) {screenRect}");
    }

    private static void LogPerf(string metricName, Stopwatch sw) =>
        Log.Info($"Perf {metricName}: {sw.ElapsedMilliseconds} ms");

    private static void TrackFirstRender(Window window, string metricName)
    {
        var sw = Stopwatch.StartNew();
        EventHandler? handler = null;
        handler = (_, _) =>
        {
            if (handler is not null)
                window.ContentRendered -= handler;
            LogPerf($"{metricName} first render", sw);
        };
        window.ContentRendered += handler;
    }

    private void StartGif(
        SD.Rectangle screenRect,
        bool captureCursor,
        int gifFps,
        string gifSize,
        int gifQuality,
        bool optimizeGifs)
    {
        SD.Size outputSize = RecordingOutputSize.CalculateGif(screenRect.Size, gifSize);
        int paletteColors = RecordingOutputSize.GifPaletteColors(gifQuality, optimizeGifs);
        _gifRecorder = new GifRecorder(screenRect, gifFps, _tempPath!, captureCursor, outputSize, paletteColors);
        _gifRecorder.Start();
    }

    private void StartMp4(CaptureParameters p)
    {
        SD.Rectangle screenRect = p.ScreenRect;
        // Every display the selection touches (or the picked subset) is composed onto
        // one canvas mirroring the real monitor layout, then cropped to the selection —
        // so single-display, cross-display, and multi-display recordings share one path.
        var composition = RecordingDisplayComposition.Create(
            screenRect,
            WF.Screen.AllScreens.Select(candidate => (candidate.DeviceName, candidate.Bounds)).ToArray(),
            p.SourceDisplays);
        if (!composition.IsUsable)
            throw new InvalidOperationException("The selected region does not overlap a display.");
        SD.Rectangle crop = composition.SourceRect;

        var audio = RecordingAudioSelection.FromChoices(p.RecordMicrophone, p.RecordSystemAudio);
        SD.Size outputSize = RecordingOutputSize.CalculateVideo(
            crop.Size,
            p.MaxResolution,
            p.ScaleHiDpiVideo,
            RecordingMonitorDpi.ScaleFor(screenRect));
        RecordingWebcamOverlayLayout? webcam = RecordingWebcamOverlayLayout.TryCreate(
            crop, p.WebcamPosition, p.WebcamSizePercent, out var layout) ? layout : null;
        _recorder = new NativeScreenRecorder(new NativeRecordingOptions(
            composition, outputSize, p.RecordingFps, p.VideoQuality, p.CaptureCursor, audio,
            RecordingAudioInputOptions.ShouldForceMono(p.RecordMicrophone, p.RecordAudioMono),
            p.MicrophoneDeviceName, webcam, p.WebcamDeviceName));
        _recorder.RecordingCompleted += OnMp4Complete;
        _recorder.RecordingFailed += OnMp4Failed;
        _recorder.Record(_tempPath!);
    }

    private void PauseRecording()
    {
        var result = RecordingPauseCoordinator.Pause(
            IsRecording,
            _stopping,
            _paused,
            PauseActiveRecorder,
            SetOverlaysPaused,
            Log.Error);

        _paused = result.IsPaused;
        if (_bar is { IsDisposed: false })
            _bar.SyncPaused(_paused); // a failed pause must not leave the bar showing "paused"
        if (result.Changed)
        {
            if (_elapsedEnabled)
                _sessionElapsed.Stop();
            Log.Info("Recording paused");
        }
        else if (IsRecording && !_stopping)
        {
            // SyncPaused snaps the glyph and the clock back; on its own that is
            // indistinguishable from a misclick, so the refusal has to say so.
            App.Toast(
                "Could not pause",
                "The recorder kept running. The take is still being captured.",
                severity: ToastSeverity.Error);
        }
    }

    private void ResumeRecording()
    {
        var result = RecordingPauseCoordinator.Resume(
            IsRecording,
            _stopping,
            _paused,
            ResumeActiveRecorder,
            SetOverlaysPaused,
            Log.Error);

        _paused = result.IsPaused;
        if (_bar is { IsDisposed: false })
            _bar.SyncPaused(_paused); // a failed resume must not leave the bar showing "recording"
        if (result.Changed)
        {
            if (_elapsedEnabled)
                _sessionElapsed.Start();
            Log.Info("Recording resumed");
        }
        else if (IsRecording && !_stopping)
        {
            App.Toast(
                "Could not resume",
                "The take is still paused. Stop it to keep what has been recorded.",
                severity: ToastSeverity.Error);
        }
    }

    private void PauseActiveRecorder()
    {
        if (_isGif)
            _gifRecorder?.Pause();
        else
            _recorder?.Pause();
    }

    private void ResumeActiveRecorder()
    {
        if (_isGif)
            _gifRecorder?.Resume();
        else
            _recorder?.Resume();
    }

    /// <summary>
    /// Takes the cursor out of the recording while the user is typing and puts it back when
    /// they stop — nobody wants to watch a pointer sit in the middle of a sentence. Applied
    /// live through the MP4 recorder or the GIF encoder's own flag.
    /// </summary>
    private void OnTypingChanged(bool typing)
    {
        bool showCursor = !typing;
        try
        {
            if (_isGif)
            {
                if (_gifRecorder is { } gif)
                    gif.CaptureCursor = showCursor;
                return;
            }

            if (_recorder is { } recorder)
                recorder.CaptureCursor = showCursor;
        }
        catch (Exception ex)
        {
            // Best effort: a recorder that refuses the change simply keeps showing the cursor.
            Log.Error("Failed to change cursor capture while typing", ex);
        }
    }

    private void SetOverlaysPaused(bool paused)
    {
        _clickOverlay?.SetPaused(paused);
        _keyOverlay?.SetPaused(paused);
    }

    private void StopRecording(bool discard)
    {
        if (!IsRecording || _stopping) return;
        _stopping = true;
        _discard = discard;
        StopElapsedTimer();
        // The click/keystroke overlays are deliberately visible to the capture, so they have
        // to go the instant the recorder stops. Everything else leaves on a fade: the bar
        // stays put in a "Saving…" state until the completion card replaces it (or, when the
        // take is being thrown away, fades out at once because there is nothing to wait for).
        CloseOverlays(); // also releases the mouse/keyboard hooks
        FadeOutDimOverlay();
        if (discard || _restarting)
            FadeOutBar();
        try
        {
            if (discard && !_restarting)
            {
                App.Toast(
                    "Recording discarded",
                    "Nothing was saved.",
                    severity: ToastSeverity.Info);
            }
            else if (_bar is { IsDisposed: false })
                _bar.BeginSaving();
        }
        catch (Exception ex) { Log.Error("Recording stop feedback failed", ex); }
        try
        {
            if (_isGif)
                StopGif();
            else if (_recorder is not null)
                _recorder.Stop(); // finalization continues in OnMp4Complete
            else
            {
                string? tempPath = _tempPath;
                CleanupAfterFailure(preserveTemp: true); // should not happen; avoid a stuck session
                ShowRecordingFailure(RecordingFailureMessage.ForRecorderFailure(
                    tempPath,
                    "The recording engine was no longer available when Stop was pressed."));
            }
        }
        catch (Exception ex)
        {
            Log.Error("Failed to stop recording", ex);
            string? tempPath = _tempPath;
            CleanupAfterFailure(preserveTemp: true);
            ShowRecordingFailure(RecordingFailureMessage.ForRecorderFailure(
                tempPath, Core.FriendlyError.For(ex)));
        }
        finally
        {
            // Never wait for a completion event to restore the desktop. Stop
            // capture first so the last MP4 frame still honors the settings.
            RestoreDesktopIcons();
            RestoreNotifications();
        }
    }

    private void StopGif()
    {
        var recorder = _gifRecorder;
        string tempPath = _tempPath!;
        bool discard = _discard;
        if (recorder is null)
        {
            CleanupAfterFailure();
            return;
        }
        _ = FinishGifAsync(recorder, tempPath, discard);
    }

    private async Task FinishGifAsync(GifRecorder recorder, string tempPath, bool discard)
    {
        bool ok = false;
        try { ok = await Task.Run(recorder.Stop).ConfigureAwait(false); }
        catch (Exception ex) { Log.Error("GIF encoder stop failed", ex); }
        await DispatchRecordingAsync(async () =>
        {
            if (!ReferenceEquals(recorder, _gifRecorder)) return;
            _gifRecorder = null;
            try
            {
                if (discard && !_restarting)
                    await Task.Run(() => TryDelete(tempPath));
                else if (ok)
                    await CompleteTakeAsync(tempPath, "gif");
                else
                    _restarting = false;
            }
            finally { EndSession(); }
            if (!ok && (!discard || File.Exists(tempPath)))
            {
                Log.Error($"GIF recording failed to finish (file kept at {tempPath})");
                ShowRecordingFailure(RecordingFailureMessage.ForRecorderFailure(
                    tempPath, "The GIF encoder could not finish the recording."));
            }
        }).ConfigureAwait(false);
    }

    // Observe both the dispatch operation and its asynchronous callback. Shutdown
    // performs its own teardown and invalidates queued completions and restarts.
    private async Task DispatchRecordingAsync(Func<Task> callback)
    {
        if (_shutdown || _dispatcher.HasShutdownStarted) return;
        try
        {
            await _dispatcher.InvokeAsync(async () =>
            {
                if (_shutdown) return;
                try { await callback(); }
                catch (Exception ex)
                {
                    Log.Error("Recording callback failed", ex);
                    CleanupAfterFailure(preserveTemp: true);
                }
            }).Task.Unwrap().ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (_shutdown || _dispatcher.HasShutdownStarted) { }
        catch (Exception ex) { Log.Error("Recording dispatcher unavailable", ex); }
    }

    // The worker releases the writer before dispatching either callback.
    private void OnMp4Complete(NativeScreenRecorder sender, string filePath)
    {
        _ = DispatchRecordingAsync(async () =>
        {
            if (!ReferenceEquals(sender, _recorder)) return;
            DisposeRecorder();
            _stopping = true;
            try
            {
                if (_discard && !_restarting)
                    await Task.Run(() => TryDelete(filePath));
                else
                    await CompleteTakeAsync(filePath, "mp4");
            }
            finally { EndSession(); }
        });
    }

    private void OnMp4Failed(NativeScreenRecorder sender, Exception error)
    {
        _ = DispatchRecordingAsync(() =>
        {
            if (!ReferenceEquals(sender, _recorder))
                return Task.CompletedTask;
            if (_discard && !_restarting)
            {
                // Discard can arrive while the encoder is still opening.
                CleanupAfterFailure();
                return Task.CompletedTask;
            }
            _restarting = false;
            Log.Error("MP4 recording failed", error);
            string? tempPath = _tempPath;
            CleanupAfterFailure(preserveTemp: true);
            ShowRecordingFailure(RecordingFailureMessage.ForRecorderFailure(tempPath, error.Message));
            return Task.CompletedTask;
        });
    }

    /// <summary>
    /// Moves the finished file into the save folder, adds it to history, and
    /// shows the Quick Access completion card (Pin / Copy / Save / Edit for MP4).
    /// </summary>
    private async Task FinalizeFileAsync(string tempPath, string extension, SD.Rectangle? screenRect)
    {
        var sw = Stopwatch.StartNew();
        try
        {
            string folder = _settings.Current.SaveFolder;
            string name = FileNamer.Next(_settings, extension);
            string finalPath = await Task.Run(() =>
            {
                RecordingFinalizationResult finalized = RecordingFileFinalizer.FinalizeToUniqueFinalPath(
                    tempPath,
                    folder,
                    name);
                if (finalized.TempFileRetained)
                    Log.Info($"Recording saved to {finalized.FinalPath}; temp duplicate retained at {tempPath}");
                try { _history.AddFile(finalized.FinalPath); }
                catch (Exception ex) { Log.Error("Failed to add recording to history", ex); }
                return finalized.FinalPath;
            });

            if (_shutdown) return;
            string savedPath = finalPath;
            bool isGif = extension.Equals("gif", StringComparison.OrdinalIgnoreCase);
            RecordingAfterActions actions = RecordingAfterActions.FromSettings(_settings.Current, isGif);
            var area = MonitorPlacement.ForRegion(screenRect).WorkingArea;
            Action<string> onEdit = isGif
                ? path => OpenGifEditor(path, area)
                : path => OpenVideoEditor(path, area);

            if (actions.CopyFile)
            {
                try
                {
                    var files = new StringCollection { savedPath };
                    WF.Clipboard.SetFileDropList(files);
                }
                catch (Exception ex) { Log.Error("Failed to copy recording file", ex); }
            }

            if (actions.ShowCompletionOverlay)
            {
                try { RecordingCompletionOverlay.Show(savedPath, _settings, onEdit, area); }
                catch (Exception ex) { Log.Error("Failed to show recording overlay", ex); }
            }

            if (actions.OpenEditor)
            {
                try { onEdit(savedPath); }
                catch (Exception ex) { Log.Error("Failed to open the editor after recording", ex); }
            }

            Log.Info($"Recording saved to {finalPath}");
            LogPerf("recording finalize", sw);
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to finalize recording (file left at {tempPath})", ex);
            ShowRecordingFailure(RecordingFailureMessage.ForFinalization(
                _settings.Current.SaveFolder,
                tempPath,
                ex));
        }
    }

    private void OpenGifEditor(string filePath, SD.Rectangle area)
    {
        var editor = new GifEditorWindow(filePath, _settings, _history, area);
        TrackFirstRender(editor, "gif editor window");
        editor.Show();
    }

    private void OpenVideoEditor(string filePath, SD.Rectangle area)
    {
        var editor = new VideoEditorWindow(filePath, _settings, _history, area);
        TrackFirstRender(editor, "video editor window");
        editor.Show();
    }

    private async Task CompleteTakeAsync(string path, string extension)
    {
        // Record() returns before the encoder opens. Keep the preceding take
        // in startup recovery until the next writer actually finalizes a file.
        string? previous = _restartBackup;
        _restartBackup = _restarting ? path : null;
        if (!_restarting)
            await FinalizeFileAsync(path, extension, _lastCapture?.ScreenRect);
        if (previous is not null)
            await Task.Run(() => TryDelete(previous));
    }

    private void EndSession()
    {
        bool wasRecording = IsRecording;
        IsRecording = false;
        _stopping = false;
        _discard = false;
        _paused = false;
        _tempPath = null;
        CloseOverlays();
        CloseDimOverlay();
        StopElapsedTimer();
        RestoreDesktopIcons();
        RestoreNotifications();
        // Finalization is done and the completion card (if any) is already on screen, so the
        // "Saving…" pill has said everything it had to say.
        FadeOutBar();
        if (wasRecording)
            NotifyTray(RecordingActiveChanged, false);

        if (!_restarting && _restartBackup is { } backup)
        {
            Log.Info($"Keeping previous take for startup recovery: {backup}");
            _restartBackup = null;
        }

        if (!_shutdown && _restarting && _lastCapture is { } capture)
        {
            _restarting = false;
            // Re-enter on a fresh dispatcher turn so the stop chain fully unwinds
            // before the new recorder starts.
            _ = DispatchRecordingAsync(() =>
            {
                if (_flowActive || IsRecording)
                {
                    _restartBackup = null; // leave the old file for recovery
                    return Task.CompletedTask;
                }
                try
                {
                    StartCapture(capture, trackBarPerf: false);
                }
                catch (Exception ex)
                {
                    Log.Error("Failed to restart recording", ex);
                    CleanupAfterFailure();
                    ShowRecordingFailure("Restart failed. The previous take is available in recording recovery.");
                }
                return Task.CompletedTask;
            });
        }
    }

    [DllImport("user32.dll")]
    private static extern bool SetWindowDisplayAffinity(nint window, uint affinity);

    [DllImport("user32.dll")]
    private static extern bool GetWindowDisplayAffinity(nint window, out uint affinity);

    // The bar latches terminal clicks before raising the request. Release
    // that latch on cancel without replacing its running clock or position.
    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_actionTaken")]
    private static extern ref bool ActionTaken(FastRecordingControlBar bar);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_dim")]
    private static extern ref StateAmount DimAmount(FastRecordingControlBar bar);

    internal static void RestoreControls(FastRecordingControlBar bar)
    {
        ActionTaken(bar) = false;
        DimAmount(bar).To(0);
        bar.Invalidate();
    }

    private void ConfirmEndTake(bool restart)
    {
        if (!IsRecording || _stopping || _lastCapture is null || _bar is not { } bar) return;
        bool wasPaused = _paused;
        try
        {
            // Do not record the confirmation or count the time spent answering it.
            if (!wasPaused) PauseRecording();
            if (!_paused) return;
            bool confirmed = ThemedMessageDialog.Confirm(null,
                restart ? "Restart recording?" : "Discard recording?",
                restart ? "Start over with the same area and options? This replaces the current take."
                        : "Delete this take without saving it?",
                restart ? "Restart" : "Discard", destructive: true);
            if (!confirmed || _shutdown || _stopping || !ReferenceEquals(bar, _bar)) return;
            _restarting = restart;
            StopRecording(discard: true);
        }
        catch (Exception ex) { Log.Error("Could not confirm recording action", ex); }
        finally
        {
            if (!_shutdown && !_stopping && ReferenceEquals(bar, _bar) && !bar.IsDisposed)
            {
                RestoreControls(bar);
                if (!wasPaused && _paused) ResumeRecording();
            }
        }
    }

    private void RestoreDesktopIcons()
    {
        if (!_desktopIconsHidden) return;
        _desktopIconsHidden = false;
        try { DesktopIcons.Show(); }
        catch (Exception ex) { Log.Error("Failed to restore desktop icons after recording", ex); }
    }

    private void RestoreNotifications()
    {
        if (!_notificationsSilenced) return;
        _notificationsSilenced = false;
        try { FocusAssist.Restore(); }
        catch (Exception ex) { Log.Error("Restoring recording notifications failed", ex); }
    }

    private void CleanupAfterFailure(bool preserveTemp = false)
    {
        if (_restarting) preserveTemp = true;
        _restarting = false;
        DisposeRecorder();
        string? temp = _tempPath;
        if (_gifRecorder is not null)
        {
            var recorder = _gifRecorder;
            _gifRecorder = null;
            // Stop releases the file handle; only then can the temp file go.
            Task.Run(() =>
            {
                try { recorder.Stop(); }
                catch (Exception ex) { Log.Error("GIF cleanup failed", ex); }
                if (!preserveTemp)
                    TryDelete(temp);
            });
        }
        else if (!preserveTemp)
        {
            TryDelete(temp);
        }
        FadeOutBar();
        CloseOverlays();
        FadeOutDimOverlay();
        EndSession();
    }

    private void ShowRecordingFailure(string message)
    {
        if (_shutdown) return;
        // The bar is TopMost, so a "Saving…" spinner would sit on top of the dialog saying the
        // save failed. It leaves before the bad news arrives.
        FadeOutBar();
        try
        {
            ThemedMessageDialog.Show(null, "Recording failed", message);
        }
        catch (Exception ex)
        {
            Log.Error("Failed to show recording error", ex);
        }
    }

    private void DisposeRecorder()
    {
        if (_recorder is null) return;
        try
        {
            _recorder.RecordingCompleted -= OnMp4Complete;
            _recorder.RecordingFailed -= OnMp4Failed;
            _recorder.Dispose();
        }
        catch (Exception ex)
        {
            Log.Error("Failed to dispose recorder", ex);
        }
        _recorder = null;
    }

    private void CloseBar()
    {
        if (_bar is null) return;
        try { _bar.Close(); }
        catch (Exception ex) { Log.Error("Failed to close recording bar", ex); }
        _bar = null;
    }

    /// <summary>Lets the bar play its exit and close itself. The reference is dropped now, so
    /// nothing can close it out from under the tween.</summary>
    private void FadeOutBar()
    {
        FastRecordingControlBar? bar = _bar;
        _bar = null;
        if (bar is null || bar.IsDisposed) return;
        try { bar.FadeOutAndClose(); }
        catch (Exception ex)
        {
            Log.Error("Failed to fade out the recording bar", ex);
            try { bar.Dispose(); }
            catch (Exception error) { Log.Error("Failed to dispose recording bar", error); }
        }
    }

    private void CloseOverlays()
    {
        if (_clickOverlay is not null)
        {
            CloseOverlay(_clickOverlay);
            _clickOverlay = null;
        }
        if (_keyOverlay is not null)
        {
            if (_keyOverlay is FastKeystrokeOverlayWindow keys) keys.TypingChanged -= OnTypingChanged;
            CloseOverlay(_keyOverlay);
            _keyOverlay = null;
        }
    }

    private static void CloseOverlay(IRecordingOverlay overlay)
    {
        try { overlay.Close(); }
        catch (Exception ex) { Log.Error("Failed to close recording overlay", ex); }
        finally
        {
            try { (overlay as IDisposable)?.Dispose(); }
            catch (Exception ex) { Log.Error("Failed to dispose recording overlay", ex); }
        }
    }

    private void CloseDimOverlay()
    {
        if (_dimOverlay is null) return;
        try { _dimOverlay.Dispose(); }
        catch (Exception ex) { Log.Error("Failed to close recording dim overlay", ex); }
        _dimOverlay = null;
    }

    /// <summary>Same, but on a fade. The reference is dropped now so a later teardown cannot
    /// dispose the overlay mid-tween.</summary>
    private void FadeOutDimOverlay()
    {
        FastRecordingDimOverlay? overlay = _dimOverlay;
        _dimOverlay = null;
        if (overlay is null) return;
        try { overlay.FadeOutAndDispose(); }
        catch (Exception ex)
        {
            Log.Error("Failed to fade out the recording dim overlay", ex);
            try { overlay.Dispose(); }
            catch (Exception error) { Log.Error("Failed to dispose recording dim overlay", error); }
        }
    }

    private static void NotifyTray<T>(Action<T>? notify, T value)
    {
        try { notify?.Invoke(value); }
        catch (Exception ex) { Log.Error("Recording tray update failed", ex); }
    }

    private void StartElapsedTimer(bool enabled)
    {
        StopElapsedTimer();
        if (!enabled)
            return;

        _elapsedEnabled = true;
        _sessionElapsed.Restart();
        _trayTimer = new DispatcherTimer(DispatcherPriority.Background)
        {
            Interval = TimeSpan.FromSeconds(1),
        };
        _trayTimer.Tick += OnElapsedTimerTick;
        _trayTimer.Start();
        NotifyTray<TimeSpan?>(RecordingElapsedChanged, TimeSpan.Zero);
    }

    private void OnElapsedTimerTick(object? sender, EventArgs e) =>
        NotifyTray<TimeSpan?>(RecordingElapsedChanged, _sessionElapsed.Elapsed);

    private void StopElapsedTimer()
    {
        if (_trayTimer is not null)
        {
            _trayTimer.Stop();
            _trayTimer.Tick -= OnElapsedTimerTick;
            _trayTimer = null;
        }
        if (!_elapsedEnabled) return;
        _elapsedEnabled = false;
        _sessionElapsed.Reset();
        NotifyTray<TimeSpan?>(RecordingElapsedChanged, null);
    }

    private static void TryDelete(string? path)
    {
        if (string.IsNullOrEmpty(path)) return;
        Exception? lastError = null;
        for (int attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                if (File.Exists(path))
                    File.Delete(path);
                return;
            }
            catch (IOException ex) when (attempt < 4)
            {
                lastError = ex;
                Thread.Sleep(150);
            }
            catch (UnauthorizedAccessException ex) when (attempt < 4)
            {
                lastError = ex;
                Thread.Sleep(150);
            }
            catch (Exception ex)
            {
                Log.Error($"Failed to delete temp recording {path}", ex);
                return;
            }
        }

        Log.Error($"Failed to delete temp recording {path}", lastError);
    }
}
