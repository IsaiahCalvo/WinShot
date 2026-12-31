using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.History;
using WinShot.Recording;
using SD = System.Drawing;
using WF = System.Windows.Forms;
using W = System.Windows;

namespace WinShot.Overlay;

public sealed class FastQuickActionsWindow : LayeredCardForm
{
    // The idle surface is only the capture thumbnail. Hover reveals four restrained corner
    // actions and one centered primary Copy control; OCR and Background stay in the menu.
    // Long enough to read three words, short enough not to be in the way. It is the floor,
    // not the whole story: StatusHoldMs stretches it for the longer lines the failure paths
    // now put here (see FlashStatus).
    private const int FlashHoldMs = 1300;
    private const int FlashFadeMs = 420;
    /// <summary>Ceiling on the stretched hold — past this the card is in the way, not helpful.</summary>
    private const int FlashHoldMaxMs = 5200;
    /// <summary>~200 wpm, the usual reading estimate, expressed per word.</summary>
    private const int FlashHoldPerWordMs = 300;
    /// <summary>Pointer travel that counts as reaching for the card rather than jitter.</summary>
    private const int FlashDismissSlop = 3;

    private static readonly List<FastQuickActionsWindow> OpenWindows = new();
    private static readonly Stack<string> RecentlyClosed = new();

    // Not readonly: the menu's rotate/flip/resize rows replace the card's pixels in place.
    private SD.Bitmap _image;
    private readonly SettingsService _settings;
    // Media-file mode: the card fronts a finished recording (mp4/gif) instead of a
    // fresh bitmap. _image is just the poster frame; copy/save/drag act on the file.
    private string? _mediaFilePath;
    private readonly bool _mediaCanEdit;
    private TimeSpan? _mediaDuration;
    private long _mediaSizeBytes;
    private int _mediaRevision;
    internal string? MediaFilePath => _mediaFilePath;
    [ThreadStatic] private static FastQuickActionsWindow? _spare;
    private bool _standby;
    private SD.Point? _firstSlot;
    private bool _parked;
    internal bool IsStandbyOrParked => _standby || _parked;

    internal static void DisposeStandby()
    {
        var standby = _spare;
        _spare = null;
        standby?.Dispose();
    }
    private Task? _releaseAfterTask;
    private readonly bool _requestMemoryCleanupOnClose;
    private readonly bool _loadPreview;
    private readonly QuickAccessOverlayTheme _theme;
    private readonly QuickAccessOverlayVisuals _visuals;
    private readonly WF.Timer _tooltipTimer = new() { Interval = 300 };
    private readonly QuickActionsContextMenu _overflowMenu = new();
    private readonly List<ActionButton> _buttons = new();
    private LayeredCardTooltip? _tooltipWindow;
    private SD.Rectangle _placedWorkingArea;
    private SD.Rectangle? _targetWorkingArea;
    private IDisposable? _enterMotion;
    private bool _enterMotionRunning;
    private FrameTimer? _exitMotionTimer;
    private FrameTimer? _stackMotionTimer;
    private IDisposable? _exitMotionClock;
    private IDisposable? _stackMotionClock;
    private WF.Timer? _autoCloseTimer;
    private long _autoCloseDueTick;
    private int _autoCloseRemainingMs;
    private SD.Rectangle _cardRect;
    private SD.Bitmap? _cardEdge;
    private SD.Rectangle _thumbRect;   // fixed-ratio, center-cropped capture preview
    private int _cornerRadius;
    // The inset every drawn element on the card shares, kept off the layout record so the
    // status flash lays out inside the same margin the corner buttons do.
    private int _controlPadding;
    private int _iconSize;
    private int _dpi;
    private readonly object _previewSync = new();
    private SD.Bitmap? _preview;
    private SD.Bitmap? _blurredPreview;
    private bool _previewClosed;
    private Task? _previewTask;
    private Task? _copyTask;
    private Task<string>? _dragFileTask;
    private Task<string?>? _historyPathTask;
    private Task? _dragReleased;
    private SD.Point _enterTarget;
    private bool _settleOnRelease;
    private DragPreview? _dragPreview;
    private bool _dragPrepared;
    private string? _historyPath;
    private int _imageVersion;
    private string? _flashMessage;
    private bool _flashIsFailure;
    private double _flashAmount;
    private FrameTimer? _flashTimer;
    private IDisposable? _flashTimerScope;
    private SD.Point _flashCursor;
    private bool _hovering;
    private double _hoverAmount;
    private IntPtr _keyHook;
    private HookProc? _keyHookProc;
    private HookProc? _dragMouseProc;
    private IDisposable? _hoverMotion;
    private int _hoverButton = -1;
    private int _pressedButton = -1;
    private int _focusedButton = -1;
    private bool _dragArmed;
    private bool _dragging;
    private bool _closed;
    private IDisposable? _copiedDwell;
    private readonly MorphIconAnimator _copyIcon;
    private bool _exitMotionStarted;
    // Off screen but still owned: the annotate editor is holding it, or "Temporarily hide"
    // cleared the corner. Either way it is NOT part of the stack — see StackedCards.
    private bool _offScreen;
    private bool _temporarilyHidden;
    private bool _returningFromStepAside;
    private IDisposable? _stepAsideMotion;
    // Same trap BeginEnterMotion documents: with animations off Motion.Run finishes INLINE
    // and onDone nulls the field before the handle is assigned, so the handle alone can
    // never say "a fade is in flight". The flag can.
    private bool _stepAsideRunning;
    /// <summary>The opacity the card sits at when it is simply on screen, captured by StepAside.</summary>
    private double _fullOpacity = 1d;

    /// <summary>
    /// How long after the pointer last did something on the card its shortcuts may still be
    /// taken off the foreground app. Long enough to read a tooltip and act on it, short
    /// enough that a pointer left in the corner is back to being just a pointer.
    /// </summary>
    private const int ShortcutArmMs = 4000;
    private long _shortcutArmedAt = long.MinValue / 2;
    private IntPtr _shortcutForeground;
    private bool _allowImmediateClose;
    private SD.Point _dragStart;

    public event Action<FastQuickActionsWindow>? EditRequested;
    public event Action<FastQuickActionsWindow>? PinRequested;
    public event Action<FastQuickActionsWindow>? OcrRequested;
    public event Action<FastQuickActionsWindow>? BackgroundRequested;

    public FastQuickActionsWindow(
        SD.Bitmap image,
        SettingsService settings,
        string? historyPath = null,
        Task<string?>? historyPathTask = null,
        SD.Rectangle? targetWorkingArea = null)
        : this(image, settings, historyPath, historyPathTask, releaseAfterTask: null, themeOverride: null, targetWorkingArea: targetWorkingArea)
    {
    }

    internal static FastQuickActionsWindow CreateForTheme(
        SD.Bitmap image,
        SettingsService settings,
        QuickAccessOverlayTheme theme)
        => new(
            image,
            settings,
            historyPath: null,
            historyPathTask: null,
            releaseAfterTask: null,
            requestMemoryCleanupOnClose: false,
            loadPreview: true,
            themeOverride: theme);

    /// <summary>
    /// The screenshot card, fronting a finished recording file instead: same
    /// chrome, but Copy puts the file on the clipboard, Save copies the file,
    /// dragging drags the file, and Edit is only offered when a video editor
    /// applies. <paramref name="thumbnail"/> ownership transfers to the window.
    /// </summary>
    public static FastQuickActionsWindow CreateForMediaFile(
        string filePath,
        SD.Bitmap thumbnail,
        SettingsService settings,
        bool canEdit,
        TimeSpan? duration = null,
        SD.Rectangle? targetWorkingArea = null)
        => new(
            thumbnail,
            settings,
            historyPath: filePath,
            historyPathTask: null,
            releaseAfterTask: null,
            themeOverride: null,
            mediaFilePath: filePath,
            mediaCanEdit: canEdit,
            mediaDuration: duration,
            targetWorkingArea: targetWorkingArea);

    private FastQuickActionsWindow(
        SD.Bitmap image,
        SettingsService settings,
        string? historyPath,
        Task<string?>? historyPathTask,
        Task? releaseAfterTask,
        bool requestMemoryCleanupOnClose = true,
        bool loadPreview = true,
        QuickAccessOverlayTheme? themeOverride = null,
        string? mediaFilePath = null,
        bool mediaCanEdit = true,
        TimeSpan? mediaDuration = null,
        bool standby = false,
        SD.Rectangle? targetWorkingArea = null)
    {
        _targetWorkingArea = targetWorkingArea;
        _standby = standby;
        _image = image;
        _settings = settings;
        _copyIcon = new(MorphIcon.QuickCopy, settings, Invalidate);
        _mediaFilePath = mediaFilePath;
        _mediaCanEdit = mediaCanEdit;
        _mediaDuration = mediaDuration;
        _mediaSizeBytes = MediaFileLength(mediaFilePath);
        _historyPath = historyPath;
        _historyPathTask = historyPathTask;
        _releaseAfterTask = releaseAfterTask;
        _requestMemoryCleanupOnClose = requestMemoryCleanupOnClose;
        _loadPreview = loadPreview;
        _theme = themeOverride ?? QuickAccessOverlayThemePalette.Current;
        _visuals = QuickAccessOverlayThemePalette.For(_theme);

        AutoScaleMode = WF.AutoScaleMode.None;
        BackColor = _visuals.CardFill;
        // The strip's duration and size are painted, not spoken, so without this a screen
        // reader could not tell a recording card from a screenshot card at all.
        AccessibleName = mediaFilePath is null ? "Quick Access capture preview" : "Quick Access recording preview";
        AccessibleDescription = mediaFilePath is null
            ? "Captured image actions. Double-click the preview to annotate. Press Tab to move through actions or Shift+F10 for more actions."
            : RecordingDescription(mediaDuration, _mediaSizeBytes, mediaCanEdit);
        DoubleBuffered = true;
        FormBorderStyle = WF.FormBorderStyle.None;
        KeyPreview = true;
        StartPosition = WF.FormStartPosition.Manual;
        TopMost = true;
        SetStyle(
            WF.ControlStyles.AllPaintingInWmPaint |
            WF.ControlStyles.OptimizedDoubleBuffer |
            WF.ControlStyles.ResizeRedraw |
            WF.ControlStyles.UserPaint,
            true);

        _placedWorkingArea = BirthWorkingArea();
        _dpi = (int)Math.Round(96 * RecordingMonitorDpi.ScaleFor(_placedWorkingArea));
        BuildLayout(image, _dpi);
        RenderFirstPreview();
        PlaceNewCard();
        BuildOverflowMenu();
        _tooltipTimer.Tick += (_, _) => ShowActionTooltip();

        MouseDown += OnOverlayMouseDown;
        MouseMove += OnOverlayMouseMove;
        MouseUp += OnOverlayMouseUp;
        MouseEnter += (_, _) =>
        {
            // Hover first: the flash left _hoverAmount at 1, so this is a no-op and the
            // blurred chrome carries straight over. Ending the flash first made SetHovering
            // ramp up from whatever EndStatusFlash had started ramping down.
            SetHovering(true);
            EndStatusFlash();
        };
        MouseLeave += (_, _) => SetHovering(false);
        KeyDown += OnOverlayKeyDown;
        FormClosed += (_, _) =>
        {
            _closed = true;
            ClosePreviewPipeline();
            StopEnterMotion();
            StopHoverMotion();
            StopStepAsideMotion();
            SetShortcutHook(false);
            OpenWindows.Remove(this);
            StopAutoCloseTimer();
            HideActionTooltip();
            // Restore-last reopens captures as images, so a media file never qualifies.
            if (_historyPath is not null && _mediaFilePath is null)
                PushRecentlyClosed(_historyPath);
            EndStatusFlash();
            DisposeImageWhenUnused();
            ReflowOpenWindowsAnimated();
        };
        if (!standby) RegisterCapture();
    }

    private void PlaceNewCard()
    {
        // Restore hidden cards before counting the new capture's stack offset.
        if (!_standby && OpenWindows.Count > 0)
        {
            foreach (var card in OpenWindows.ToArray())
                if (card._temporarilyHidden) card.ComeBack();
        }
        PositionFromSettings();
    }

    private void RegisterCapture()
    {
        OpenWindows.Add(this);

        if (_historyPathTask is not null)
            _ = WatchHistoryPathAsync(_historyPathTask);

        StartAutoCloseTimer();
    }

    protected override bool ShowWithoutActivation => true;


    protected override void OnFormClosing(WF.FormClosingEventArgs e)
    {
        bool systemClose = e.CloseReason is
            WF.CloseReason.ApplicationExitCall or
            WF.CloseReason.TaskManagerClosing or
            WF.CloseReason.WindowsShutDown;
        if (!_allowImmediateClose &&
            !systemClose &&
            Motion.CaptureFeedbackEnabled &&
            Visible &&
            IsHandleCreated &&
            !IsDisposed)
        {
            e.Cancel = true;
            BeginExitMotion();
        }

        base.OnFormClosing(e);
    }

    protected override WF.CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            // A tool window needs no hidden taskbar owner. Remove WS_EX_APPWINDOW
            // as well so Windows never adds the card to the taskbar or Alt+Tab.
            cp.ExStyle = (cp.ExStyle & ~0x40000) | 0x80;
            return cp;
        }
    }

    protected override WF.AccessibleObject CreateAccessibilityInstance()
        => new OverlayAccessibleObject(this);

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        int handleDpi = GetDpiForWindow(Handle);
        if (handleDpi > 0 && handleDpi != _dpi)
        {
            _dpi = handleDpi;
            BuildLayout(_image, _dpi);
            RenderFirstPreview();
            PositionFromSettings();
        }
        // Trim only after Windows confirms the actual monitor DPI.
        if (!_standby) TrimStackToCapacity();
    }

    public static FastQuickActionsWindow CreateWithDeferredImageRelease(
        SD.Bitmap image,
        SettingsService settings,
        Task<string?> historyPathTask,
        Task releaseAfterTask,
        SD.Rectangle? targetWorkingArea = null)
    {
        var card = _spare;
        _spare = null;
        var dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        dispatcher.BeginInvoke(() => PrepareSpare(settings), System.Windows.Threading.DispatcherPriority.ApplicationIdle);
        if (card is null || card.IsDisposed || card._settings != settings ||
            card._theme != QuickAccessOverlayThemePalette.Current)
        {
            card?.Dispose();
            return new(image, settings, historyPath: null, historyPathTask, releaseAfterTask,
                themeOverride: null, targetWorkingArea: targetWorkingArea);
        }

        card._targetWorkingArea = targetWorkingArea;
        card.BindCapture(image, historyPathTask, releaseAfterTask);
        card._standby = false;
        card.PlaceNewCard();
        card.RegisterCapture();
        card.TrimStackToCapacity();
        return card;
    }

    private void BindCapture(SD.Bitmap image, Task<string?> historyPathTask, Task releaseAfterTask)
    {
        _image.Dispose();
        _image = image;
        _historyPathTask = historyPathTask;
        _releaseAfterTask = releaseAfterTask;
        var area = BirthWorkingArea();
        if (area != _placedWorkingArea)
        {
            // Settle any WM_DPICHANGED suggested bounds on the hidden handle
            // before applying our own pixel layout for the new monitor.
            _placedWorkingArea = area;
            Location = area.Location;
        }
        int dpi = (int)Math.Round(96 * RecordingMonitorDpi.ScaleFor(area));
        var layout = QuickAccessOverlayLayout.Calculate(image.Size, _settings.Current.OverlaySizePercent, dpi);
        if (dpi != _dpi || layout.ClientSize != ClientSize)
        {
            _dpi = dpi;
            BuildLayout(image, dpi);
        }
        RenderFirstPreview();
        PrepareDragGhost();
    }

    // Keep one unused form per UI thread. A live capture never goes back into
    // this slot: its events, image, history and drag lifetime stay independent.
    internal static void Warm(SettingsService settings)
    {
        if (_spare is not null) return;
        var dispatcher = System.Windows.Threading.Dispatcher.CurrentDispatcher;
        dispatcher.ShutdownStarted += (_, _) => DisposeStandby();
        PrepareSpare(settings);
        if (_spare is not { } card) return;
        // Exercise the same binding and rendering code as a real capture.
        // Keep the sample out of the card stack, auto-close and history.
        card.BindCapture(new SD.Bitmap(32, 32), Task.FromResult<string?>(null), Task.CompletedTask);
        card.TrimStackToCapacity();
        using var frame = new SD.Bitmap(card.Width, card.Height);
        using (var graphics = SD.Graphics.FromImage(frame))
        using (var args = new WF.PaintEventArgs(graphics, card.ClientRectangle))
            card.OnPaint(args);
        card.BeginEnterMotion();
        card.StopEnterMotion();
        card.PositionFromSettings();
        _ = card.WatchHistoryPathAsync(Task.FromResult<string?>(null));
        string path = Path.Combine(Path.GetTempPath(), Guid.NewGuid() + ".png");
        try { ImageSaver.SaveFastPng(frame, path); }
        finally { File.Delete(path); }
    }

    private static void PrepareSpare(SettingsService settings)
    {
        if (_spare is not null) return;
        var sample = new SD.Bitmap(32, 32);
        FastQuickActionsWindow? card = null;
        try
        {
            card = new FastQuickActionsWindow(sample, settings, null, null, null, standby: true);
            card.PrepareDragGhost();
            card.Show();
            card._parked = true;
            card.WarmLayeredShadow();
            _spare = card;
        }
        catch (Exception ex)
        {
            if (card is null) sample.Dispose();
            else card.Dispose();
            Log.Error("Quick Access prewarm failed", ex);
        }
    }

    public static string? PopRecentlyClosed()
    {
        lock (RecentlyClosed)
        {
            while (RecentlyClosed.Count > 0)
            {
                string path = RecentlyClosed.Pop();
                if (File.Exists(path)) return path;
            }
        }
        return null;
    }

    public SD.Bitmap CloneImage() => CaptureService.CloneBitmap(_image);

    /// <summary>The card's own rounded rectangle in screen pixels — where a pin grows from.</summary>
    internal SD.Rectangle CardScreenBounds =>
        IsHandleCreated && !IsDisposed ? RectangleToScreen(_cardRect) : Bounds;

    /// <summary>
    /// Computes the screen rectangle this card will occupy when it returns to the Quick Access
    /// stack, without moving or showing the window yet.
    /// </summary>
    internal SD.Rectangle PredictReturnSlotBounds()
    {
        SD.Rectangle area = PlacedOrBirthWorkingArea();
        int offset = OpenWindows.ToArray()
            .Where(w => !ReferenceEquals(w, this) && w.Visible && !w._exitMotionStarted && !w._offScreen && area.IntersectsWith(w.Bounds))
            .Sum(w => w.Height + QuickAccessOverlayLayout.StackGutter(w._dpi));
        SD.Point slot = QuickAccessOverlayLayout.Place(
            area, Size, _settings.Current.OverlayPosition, offset, _dpi);
        return new SD.Rectangle(slot, Size);
    }

    /// <summary>
    /// Predicts the next Quick Access stack slot on <paramref name="workingArea"/> for a
    /// standalone editor (History, Pin, File Open) flying down into a newly created card.
    /// </summary>
    internal static SD.Rectangle PredictSlotBounds(SD.Rectangle workingArea, SettingsService settings)
    {
        double scale = WinShot.Recording.RecordingMonitorDpi.ScaleFor(workingArea);
        int dpi = Math.Max(96, (int)Math.Round(96 * scale));
        SD.Size size = QuickAccessOverlayLayout.Calculate(
            new SD.Size(160, 100), settings.Current.OverlaySizePercent, dpi).ClientSize;
        int offset = OpenWindows.ToArray()
            .Where(w => w.Visible && !w._exitMotionStarted && !w._offScreen && workingArea.IntersectsWith(w.Bounds))
            .Sum(w => w.Height + QuickAccessOverlayLayout.StackGutter(w._dpi));
        SD.Point slot = QuickAccessOverlayLayout.Place(
            workingArea, size, settings.Current.OverlayPosition, offset, dpi);
        return new SD.Rectangle(slot, size);
    }

    /// <summary>
    /// Closes without the exit flight. For a handoff where something else takes the card's
    /// place on screen: two copies of the same capture, one growing and one flying off,
    /// reads as a duplicate rather than as one object moving.
    /// </summary>
    internal void CloseWithoutMotion()
    {
        _allowImmediateClose = true;
        Close();
    }

    protected override void SetVisibleCore(bool value)
    {
        if (!_parked || !value)
        {
            _parked = false;
            base.SetVisibleCore(value);
            return;
        }

        // The standby HWND already has a transparent frame. Present the real
        // capture on the first Show, then use the normal hide/restore path.
        _parked = false;
        Invalidate();
        OnVisibleChanged(EventArgs.Empty);
    }

    protected override void OnVisibleChanged(EventArgs e)
    {
        if (_standby)
        {
            base.OnVisibleChanged(e);
            return;
        }
        if (Visible)
        {
            // The explicit target belongs to the first show only. Reopening
            // uses the placed monitor, or a live fallback after undocking.
            _targetWorkingArea = null;
            PrepareDragGhost();
        }
        if (Visible)
        {
            // Before the first paint, not from Shown: Shown fires after the window has
            // already painted once at its settled slot, which is a visible flash of the
            // card at its destination before the slide-in starts. A card coming back from
            // StepAside brings its own fade instead — it never left the stack's corner.
            if (!_returningFromStepAside)
                BeginEnterMotion();
            SetShortcutHook(_hovering);
            QueuePreviewLoad();
        }
        base.OnVisibleChanged(e);
    }

    private void QueuePreviewLoad()
    {
        if (!_loadPreview || _closed || IsDisposed || PreviewPipelineClosed())
            return;

        try
        {
            BeginInvoke(new Action(() =>
            {
                if (_standby || _closed || IsDisposed || PreviewPipelineClosed())
                    return;
                Core.FirstRunWelcomeWindow.DismissLive();
                // Not "once ever": RenderFirstPreview drops the blurred pair every time it
                // runs, and only this pass makes another one. So re-run whenever the last
                // one has finished and left no blur behind — never while one is in flight,
                // which is what the old `??=` was really protecting.
                if (_previewTask is null || (_previewTask.IsCompleted && _blurredPreview is null))
                    _previewTask = LoadPreviewAsync();
            }));
        }
        catch (InvalidOperationException) when (_closed || IsDisposed || PreviewPipelineClosed())
        {
            // A Shown/Visible callback raced the native handle being torn down.
        }
    }

    private void SetHovering(bool hovering)
    {
        if (_hovering == hovering) return;
        if (hovering)
        {
            foreach (var window in OpenWindows.ToArray().Where(w => !ReferenceEquals(w, this)))
                window.SetHovering(false);
            PauseAutoCloseTimer();
        }
        else if (!_overflowMenu.Visible)
        {
            ResumeAutoCloseTimer();
        }
        _hovering = hovering;
        if (hovering)
            ArmShortcuts();
        else
        {
            SetHover(-1);
            SetPressed(-1);
        }
        BeginHoverMotion(hovering ? 1d : 0d);
        SetShortcutHook(hovering);
        Invalidate();
    }

    /// <summary>
    /// The card is deliberately never activated — it appears without stealing focus — so
    /// nothing was ever delivering the Ctrl chords its own tooltips and menu advertise. A
    /// tooltip names a chord only when the hook claims it on hover, which is why Close and
    /// Save name no chord at all: theirs work once the card has been clicked into. A
    /// low-level keyboard hook, installed only while the pointer is actually on the card,
    /// routes the ones <see cref="QuickActionsMenu.ClaimsKey"/> allows into its handler and
    /// swallows them; every other key goes straight through to whatever the user is working
    /// in — including Ctrl+S and Ctrl+W, which are deliberately not claimable on hover.
    ///
    /// Hover is not focus, which is why the hook claims nothing but those chords AND
    /// nothing outside the arming window below. The bare letters, Tab, Enter and Escape
    /// still work — through the real KeyDown, once the card has actually been clicked into.
    /// </summary>
    private void SetShortcutHook(bool wanted)
    {
        bool install = wanted && Visible && !_closed && !IsDisposed;
        if (install == (_keyHook != IntPtr.Zero))
            return;

        if (install)
        {
            // The delegate has to outlive this call or the CLR collects it and the next
            // keystroke calls into freed memory.
            _keyHookProc = OnShortcutKey;
            _keyHook = SetWindowsHookExW(WhKeyboardLl, _keyHookProc, GetModuleHandleW(null), 0);
            if (_keyHook == IntPtr.Zero)
            {
                _keyHookProc = null;
                Log.Error($"Failed to install the quick-actions shortcut hook (error {Marshal.GetLastWin32Error()})");
            }
            return;
        }

        if (!UnhookWindowsHookEx(_keyHook))
            Log.Error("Failed to remove the quick-actions shortcut hook");
        _keyHook = IntPtr.Zero;
        _keyHookProc = null;
    }

    /// <summary>
    /// Records that the pointer is doing something on the card right now, which is the only
    /// thing that lets the hook swallow a chord out of the foreground app.
    /// </summary>
    private void ArmShortcuts()
    {
        _shortcutArmedAt = Environment.TickCount64;
        _shortcutForeground = GetForegroundWindow();
    }

    /// <summary>
    /// Hover alone is not enough to outrank the window the user is typing in. The bottom-
    /// right corner is a normal place to park a pointer, and by default the card never
    /// auto-closes, so a card sitting there is not intent. The chords whose misfires cannot
    /// be seen or undone are gone from <see cref="QuickActionsMenu.ClaimsKey"/> entirely;
    /// these two conditions narrow what is left, at no cost a user would notice:
    ///
    /// - the pointer has to have done something on the card in the last few seconds. A
    ///   parked pointer is not intent; reaching for the card and pressing Ctrl+C is.
    /// - focus must not have moved since. Alt+Tabbing away while the pointer stays on the
    ///   card is the exact repro, and the foreground window changing is what says so.
    ///
    /// ponytail: a time window rather than real focus, because the card must not steal
    /// focus. If it ever grows a "keep me armed" affordance, this is where it hangs.
    /// </summary>
    private bool ShortcutsAreArmed()
        => Environment.TickCount64 - _shortcutArmedAt <= ShortcutArmMs
           && GetForegroundWindow() == _shortcutForeground;

    /// <summary>
    /// Whether this card has an Edit action at all — every screenshot card does, a recording
    /// only when there is a video editor behind it. Same condition BuildButtons and
    /// <see cref="QuickActionsMenu.Rows"/> use to decide whether to offer one.
    /// </summary>
    private bool CanEdit => _mediaFilePath is null || _mediaCanEdit;

    /// <summary>
    /// The Ctrl/Shift/Alt state a low-level keyboard hook cannot get any other way.
    /// <c>KBDLLHOOKSTRUCT</c> carries a virtual key and nothing else, and
    /// <see cref="WF.Control.ModifierKeys"/> is <c>GetKeyState</c> — which reports the state
    /// as of the last keyboard message THIS thread read from its own queue. The card is
    /// never activated, so its thread never reads those messages and ModifierKeys is
    /// permanently <see cref="WF.Keys.None"/>: the hook claimed nothing, ever.
    /// <c>GetAsyncKeyState</c> asks the hardware instead, which is what the app's other
    /// low-level keyboard hook does (Recording/FastKeystrokeOverlayWindow.cs:246).
    /// </summary>
    private static WF.Keys HeldModifiers()
    {
        WF.Keys held = WF.Keys.None;
        if (IsKeyDown(VkControl)) held |= WF.Keys.Control;
        if (IsKeyDown(VkShift)) held |= WF.Keys.Shift;
        if (IsKeyDown(VkMenu)) held |= WF.Keys.Alt;
        return held;
    }

    private static bool IsKeyDown(int vk) => (GetAsyncKeyState(vk) & 0x8000) != 0;

    private IntPtr OnShortcutKey(int code, IntPtr wParam, IntPtr lParam)
    {
        IntPtr hook = _keyHook;
        if (code >= 0 && _hovering && !_closed && !IsDisposed && ShortcutsAreArmed())
        {
            long message = wParam.ToInt64();
            if (message is WmKeyDown or WmSysKeyDown)
            {
                var data = Marshal.PtrToStructure<KeyboardHookStruct>(lParam);
                WF.Keys keyData = (WF.Keys)data.VirtualKey | HeldModifiers();
                if (QuickActionsMenu.ClaimsKey(keyData, CanEdit))
                {
                    // Posted, not called: the action can open the context menu, and doing
                    // that from inside a hook callback runs a modal loop in the hook.
                    try
                    {
                        BeginInvoke(new Action(() =>
                        {
                            if (!_closed && !IsDisposed)
                                OnOverlayKeyDown(this, new WF.KeyEventArgs(keyData));
                        }));
                    }
                    catch (Exception ex)
                    {
                        Log.Error("Quick-actions shortcut could not be delivered", ex);
                        return CallNextHookEx(hook, code, wParam, lParam);
                    }
                    return new IntPtr(1);
                }
            }
        }
        return CallNextHookEx(hook, code, wParam, lParam);
    }

    /// <summary>
    /// Cross-fades the hover chrome — scrim, blurred thumbnail, buttons — instead of
    /// snapping it on. Slow enough not to flicker as the pointer transits the card, fast
    /// enough to feel instant. Nothing moves: only opacity changes, so there is still zero
    /// layout shift on hover. A card that is not on screen jumps to the end state — nobody
    /// is watching a transition on a hidden window, and the render harness paints without
    /// a message pump.
    /// </summary>
    private void BeginHoverMotion(double target)
    {
        // A message borrows the frosted thumbnail wholesale. MouseLeave ramps hover back to
        // 0 without ending the flash, so a fast flick off the card dissolved the backdrop
        // out from under a message that was not itself changing. EndStatusFlash runs this
        // ramp itself once the message is gone, which is where the blur is meant to clear.
        if (_flashMessage is not null && target < _hoverAmount)
            return;

        _hoverMotion?.Dispose();
        _hoverMotion = null;

        if (!Visible || !IsHandleCreated || _closed || IsDisposed)
        {
            _hoverAmount = target;
            return;
        }

        double start = _hoverAmount;
        if (Math.Abs(target - start) < 0.001)
        {
            _hoverAmount = target;
            return;
        }

        _hoverMotion = Motion.Run(
            Motion.QuickMs,
            Motion.EaseOutCubic,
            eased =>
            {
                if (_closed || IsDisposed)
                    return;
                _hoverAmount = start + (target - start) * eased;
                Invalidate(_cardRect);
            },
            () => _hoverMotion = null);
    }

    private void StopHoverMotion()
    {
        _hoverMotion?.Dispose();
        _hoverMotion = null;
    }

    protected override SD.Rectangle LayeredCardBounds => _cardRect;
    protected override float LayeredCornerRadius => _cornerRadius;
    protected override bool LayeredContentVisible => !_standby && !_parked;
    protected override int LayeredShadowPadding => Math.Max(4, _dpi / 12);

    protected override void OnPaint(WF.PaintEventArgs e)
    {
        var g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.Clear(_visuals.CardFill);

        bool flashing = _flashMessage is not null;
        // A message reuses the hover treatment verbatim: FlashStatus seeds _hoverAmount to
        // 1, so there is one value driving the chrome whether hover or a message raised it.
        double hover = Math.Clamp(_hoverAmount, 0d, 1d);
        DrawThumbnail(g, hover);

        // The hover chrome stays out of the way while a message is up — the cursor is
        // usually still over the card from the menu click that triggered it.
        bool chrome = !flashing && !_dragging && hover > 0d;
        if (chrome)
        {
            using var scrim = new SD.SolidBrush(Fade(_visuals.HoverTint, hover));
            g.FillRectangle(scrim, _cardRect);
        }

        // After the hover scrim, before the buttons. Drawn under it, the strip's own scrim
        // and its digits took the hover tint on top of them and the duration fell from
        // 5.2:1 to 2.7:1 — under the floor in the one state TextRun places the text to
        // survive. The strip is a label over the capture, not part of it, so the hover
        // scrim belongs underneath it. A status message still covers the strip, as before:
        // while a message is up the card is the message.
        DrawMediaStrip(g);
        DrawStatusFlash(g);

        if (chrome)
        {
            for (int i = 0; i < _buttons.Count; i++)
            {
                DrawButton(g, _buttons[i], i == _hoverButton, i == _pressedButton, hover);
                if (i == _focusedButton)
                    DrawFocus(g, _buttons[i], hover);
            }
        }

        if (_dragging)
        {
            using var dim = new SD.SolidBrush(SD.Color.FromArgb(48, SD.Color.Black));
            g.FillRectangle(dim, _cardRect);
        }
        DrawCardEdge(g);
    }

    /// <summary>
    /// A hairline on the card's own edge, drawn over everything else. The card is mostly
    /// the capture itself, so a screenshot of something dark sitting on a dark desktop has
    /// no visible boundary — the shadow alone does not carry it.
    /// </summary>
    private void DrawCardEdge(SD.Graphics g)
    {
        // Keep the hairline one pixel inside the outer alpha boundary.
        _cardEdge ??= PopupChrome.RenderHairline(new SD.Size(_cardRect.Width - 2, _cardRect.Height - 2),
            _cornerRadius - 1, _visuals.CardEdge);
        DrawHairline(g, _cardEdge, _cardRect.X + 1, _cardRect.Y + 1, 1d);
    }

    private static void DrawHairline(SD.Graphics g, SD.Bitmap border, int x, int y, double alpha)
    {
        var state = g.Save();
        try
        {
            // The bitmap already encodes coverage. A second filtering pass
            // spreads the first row and column over their neighbours.
            g.SmoothingMode = SmoothingMode.None;
            g.InterpolationMode = InterpolationMode.NearestNeighbor;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            DrawGlyph(g, border, x, y, alpha);
        }
        finally { g.Restore(state); }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            if (_standby) _image.Dispose();
            bool removed = OpenWindows.Remove(this);
            _closed = true;
            ClosePreviewPipeline();
            StopEnterMotion();
            StopHoverMotion();
            StopStepAsideMotion();
            SetShortcutHook(false);
            StopExitMotionTimer();
            StopStackMotionTimer();
            StopAutoCloseTimer();
            // A card disposed mid-flash used to leave its timer running; now that the flash
            // also holds the high-resolution clock, leaking it would keep timeBeginPeriod(1)
            // raised for the life of the process.
            EndStatusFlash();
            _copiedDwell?.Dispose();
            _copiedDwell = null;
            _copyIcon.Dispose();
            HideActionTooltip();
            _tooltipTimer.Dispose();
            _dragPreview?.Dispose();
            _dragPreview = null;
            _overflowMenu.Dispose();
            _cardEdge?.Dispose();
            foreach (var button in _buttons)
                button.Dispose();
            if (removed)
                ReflowOpenWindowsAnimated();
        }
        base.Dispose(disposing);
    }

    private void BuildLayout(SD.Bitmap image, int dpi)
    {
        var size = CaptureService.GetBitmapSize(image);
        var layout = QuickAccessOverlayLayout.Calculate(size, _settings.Current.OverlaySizePercent, dpi);
        ClientSize = layout.ClientSize;
        _cardEdge?.Dispose();
        _cardEdge = null;
        _cardRect = layout.CardBounds;
        _thumbRect = layout.ThumbnailBounds;
        _cornerRadius = layout.CornerRadius;
        _controlPadding = layout.ControlPadding;
        _iconSize = layout.IconSize;

        BuildButtons(layout);
    }

    private void BuildButtons(QuickAccessOverlayLayout layout)
    {
        foreach (var button in _buttons)
            button.Dispose();
        _buttons.Clear();
        int left = _cardRect.Left + layout.ControlPadding;
        int right = _cardRect.Right - layout.ControlPadding - layout.IconSize;
        int top = _cardRect.Top + layout.ControlPadding;
        int bottom = _cardRect.Bottom - layout.ControlPadding - layout.IconSize;
        // Preserve the user's verified action placement while using the selected HTML design.
        AddIconButton(PinAsset, "Pin to the screen", "Pin", "Pin", left, top, layout.IconSize, RequestPin);
        // No chord on Close and Save. A tooltip is a hover surface, and hover is exactly the
        // state where QuickActionsMenu.ClaimsKey deliberately does NOT claim Ctrl+W and
        // Ctrl+S — the hook passes them to the app underneath, so the card would be
        // advertising a chord that silently closes the user's browser tab or saves their
        // document instead. Both still work once the card has been clicked into, and the
        // context menu (which you can only reach by clicking the card) still lists them.
        AddIconButton("quick-access-close.svg", "Close", "Close", "Close", right, top, layout.IconSize, Close);
        if (_mediaFilePath is null)
            AddIconButton("quick-access-edit.svg", "Open Annotate tool (Ctrl+E)", "Annotate", "Edit", left, bottom, layout.IconSize, RequestEdit);
        else if (_mediaCanEdit)
            AddIconButton("quick-access-edit.svg", "Open video editor (Ctrl+E)", "Edit video", "Edit", left, bottom, layout.IconSize, RequestEdit);
        AddIconButton("quick-access-save.svg", "Save", "Save", "Save", right, bottom, layout.IconSize, SaveFromInput);

        int pillX = _cardRect.Left + (_cardRect.Width - layout.PillWidth) / 2;
        int pillTop = _cardRect.Top + (_cardRect.Height - layout.PillHeight) / 2;

        AddCopyButton("Copy", "Copy (Ctrl+C)", pillX, pillTop, layout.PillWidth, layout.PillHeight, () => CopyAsync(keepOpen: IsAltDown()));
        _focusedButton = Math.Clamp(_focusedButton, -1, _buttons.Count - 1);
    }

    /// <summary>The card's pin glyph. The sweep briefly shipped an outline/filled PAIR here,
    /// swapping in a solid twin once a capture was pinned — dropped because the default pin
    /// is a FILLED mark already (see <c>quick-access-pin.svg</c>), so the "state change" cost
    /// the card its own angled thumbtack and bought nothing legible at 16-32 px. The card's
    /// idle look is pinned; a state affordance on it needs a design decision, not a swap.</summary>
    private const string PinAsset = "quick-access-pin.svg";

    private bool _pinned;

    /// <summary>Every route to pinning — the button, <c>P</c>, and the context menu row —
    /// goes through here so one capture can only be pinned once.</summary>
    private void RequestPin()
    {
        // A pin dismisses the card, but the dismissal is animated, and a second press landing
        // inside that exit would put a second copy of the same shot on screen.
        if (_pinned)
            return;
        _pinned = true;
        PinRequested?.Invoke(this);
    }

    private void AddIconButton(
        string assetName,
        string tip,
        string name,
        string tooltipText,
        int x,
        int y,
        int size,
        Action action)
        => _buttons.Add(new ActionButton(
            tip,
            name,
            tooltipText,
            new SD.Rectangle(x, y, size, size),
            action,
            ActionButtonShape.Circle,
            size / 2,
            CreateSvgIcon(assetName, Math.Max(14, (int)Math.Round(size * 0.56)), _visuals.Glyph)));

    internal static int CopyGlyphSize(int height) => Math.Max(14, (int)Math.Round(height * 0.52));

    private void AddCopyButton(string label, string tip, int x, int y, int width, int height, Action action)
        => _buttons.Add(new ActionButton(
            tip,
            "Copy",
            "Copy",
            new SD.Rectangle(x, y, width, height),
            action,
            ActionButtonShape.Pill,
            height / 2,
            null)
        {
            Label = _copyIcon.Icon == MorphIcon.Check ? "Copied" : label,
            // 25px in the 512px HTML reference scales to roughly 9px on this 192px card.
            LabelFont = ThemePalette.UiFont(ThemePalette.PinnedCardLabelPt),
        });

    /// <summary>
    /// Blurs the thumbnail and prints a short line over it for a beat, then clears. Used
    /// where a tray toast would be more ceremony than the message deserves — "Text copied"
    /// belongs on the thing the text came from.
    /// </summary>
    public void FlashStatus(string message) => FlashStatus(message, failure: false);

    /// <summary>
    /// The failure form of the same line. Two things change, both timing — the pinned card's
    /// chrome is not to be restyled, so a failure cannot wear a colour or a glyph here:
    /// the hold stretches to the length of the message (a thirteen-word FriendlyError
    /// sentence needs about four seconds where "Text copied" needs one), and the card does
    /// not resume its auto-close afterwards, so a hard failure cannot erase itself and take
    /// the capture with it a second later.
    /// </summary>
    private void FlashStatus(string message, bool failure)
    {
        // Off screen too, not just closed: a card stepped aside for the annotate editor is
        // still a real window with a real _cardRect, so the message was painted onto
        // something the user cannot see. _offScreen rather than Visible — it is set the
        // moment the gesture starts, where Visible only clears when the fade lands 140 ms
        // later, and it is false on a card that simply has not been shown yet.
        if (_closed || IsDisposed || _offScreen) return;
        if (InvokeRequired)
        {
            BeginInvoke(new Action(() => FlashStatus(message, failure)));
            return;
        }

        _flashMessage = message;
        _flashIsFailure = failure;
        _flashAmount = 1.0;
        // The message wears the hover chrome, so seed the hover tween rather than forcing
        // it in OnPaint: the pointer arriving mid-message then hands over with nothing to
        // do, instead of the card snapping sharp for a frame and blurring back in.
        //
        // Set, not tweened, and deliberately NOT the mirror of the EaseOutCubic ramp
        // EndStatusFlash uses on the way out. The chrome is not transitioning here — it is
        // part of the message, which arrives whole (_flashAmount is 1 on the same line) the
        // instant the row is clicked. Ramping it in would show the message sharp for 140 ms
        // and blur it afterwards. Both halves of the message leave together instead.
        StopHoverMotion();
        _hoverAmount = 1.0;
        // Where the pointer was when the message went up. Reaching for the card dismisses
        // it; the pointer merely sitting there — it usually is, the menu was just clicked —
        // does not, or the message would never be seen.
        _flashCursor = WF.Cursor.Position;
        PauseAutoCloseTimer();

        _flashTimer?.Stop();
        _flashTimer?.Dispose();
        // Frame interval and timer scope match the exit/restack loops below; at 30 ms with
        // Windows' default ~15.6 ms tick this ran at ~32 fps and coalesced. Hold and fade
        // timings are unchanged — only the smoothness.
        _flashTimerScope ??= Motion.Acquire();
        _flashTimer = new FrameTimer();
        long start = Environment.TickCount64;
        int hold = StatusHoldMs(message);
        _flashTimer.Tick += (_, _) =>
        {
            long elapsed = Environment.TickCount64 - start;
            if (elapsed <= hold)
                return;

            double fade = (elapsed - hold) / (double)FlashFadeMs;
            if (fade >= 1.0)
            {
                EndStatusFlash();
                return;
            }
            _flashAmount = 1.0 - Motion.EaseOutCubic(fade);
            if (!_closed && !IsDisposed)
                Invalidate(_cardRect);
        };
        _flashTimer.Start();
        Invalidate(_cardRect);
    }

    /// <summary>
    /// How long a message holds before it starts to fade. "Text copied" reads in a glance and
    /// keeps the beat it always had; a failure line is a whole sentence and used to be gone
    /// before it could be read. Pure so the curve can be checked without a window.
    /// </summary>
    internal static int StatusHoldMs(string? message)
    {
        int words = message?.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).Length ?? 0;
        return Math.Clamp(words * FlashHoldPerWordMs, FlashHoldMs, FlashHoldMaxMs);
    }

    /// <summary>
    /// Says an action failed on whichever surface is still there. The card is the right place
    /// while it is under the pointer that clicked the row; after an auto-close, an Escape or
    /// the next capture landing there is nothing left to paint on and FlashStatus returns
    /// silently, so the same line goes to the corner toast — which outlives the card by
    /// design, and is why the share paths were given it in the first place.
    /// </summary>
    private void ReportActionFailure(string title, Exception ex)
    {
        string message = FriendlyError.For(ex);
        // On screen, not merely alive: the annotate hand-off deliberately takes the card off
        // screen, and "Your annotations didn't reach the card" is reported on exactly that
        // path. Off screen it goes to the toast below, which is what this doc already claims.
        if (!_closed && !IsDisposed && !_offScreen)
            // The card has room for one line, and the toast shows title + message. When
            // FriendlyError falls through to its catch-all the message names nothing at all,
            // so the card carries the title instead — the same failure should not read as
            // "Something went wrong" or as "Couldn't save the capture" depending only on
            // whether the auto-close timer happened to fire first.
            FlashStatus(message == FriendlyError.Generic ? title : message, failure: true);
        else
            ShowCardToast(title, message, Core.ToastSeverity.Error);
    }

    /// <summary>
    /// Clears a message once the pointer actually travels over the card. Compared against
    /// the position the message went up at rather than firing on any MouseMove: closing the
    /// context menu delivers one over a pointer that never moved.
    /// </summary>
    private void DismissStatusFlashOnPointerMove()
    {
        if (_flashMessage is null)
            return;

        SD.Point now = WF.Cursor.Position;
        if (Math.Abs(now.X - _flashCursor.X) <= FlashDismissSlop &&
            Math.Abs(now.Y - _flashCursor.Y) <= FlashDismissSlop)
            return;

        EndStatusFlash();
    }

    private void EndStatusFlash()
    {
        _flashTimer?.Stop();
        _flashTimer?.Dispose();
        _flashTimer = null;
        _flashTimerScope?.Dispose();
        _flashTimerScope = null;
        _flashAmount = 0;
        _flashMessage = null;
        bool wasFailure = _flashIsFailure;
        _flashIsFailure = false;
        if (_closed || IsDisposed)
            return;
        Invalidate(_cardRect);
        if (!_hovering)
        {
            // The chrome the message borrowed goes back the way hover's does — the blur
            // clearing with the message rather than a frame after it.
            BeginHoverMotion(0d);
            // A failure leaves the card up. Resuming the countdown here would dismiss the
            // capture moments after telling the user something went wrong with it, and the
            // only record left would be the log line.
            if (!wasFailure)
                ResumeAutoCloseTimer();
        }
    }

    /// <summary>
    /// The hover treatment exactly — same blurred thumbnail, same tint — with the message
    /// where the action buttons would be. Only the message fades; the blur clears with it,
    /// the same way hover's does when the pointer leaves.
    /// </summary>
    private void DrawStatusFlash(SD.Graphics g)
    {
        if (_flashMessage is null)
            return;

        using (var scrim = new SD.SolidBrush(_visuals.StatusTint))
        using (var cardPath = GdiPaths.RoundedRect(_cardRect, _cornerRadius))
            g.FillPath(scrim, cardPath);

        int alpha = (int)Math.Round(255 * Math.Clamp(_flashAmount, 0, 1));
        if (alpha <= 2)
            return;

        // The same understated face the Copy pill uses — this is a status line, not a banner.
        using var font = ThemePalette.UiFont(ThemePalette.PinnedCardLabelPt);
        using var text = new SD.SolidBrush(SD.Color.FromArgb(alpha, _visuals.Glyph));
        using var format = new SD.StringFormat
        {
            Alignment = SD.StringAlignment.Center,
            LineAlignment = SD.StringAlignment.Center,
            Trimming = SD.StringTrimming.EllipsisCharacter,
        };
        // Inside the same margin every other element on the card sits in. The rect used to be
        // _cardRect exactly, which was invisible while the only message was "Text copied" and
        // ran a wrapped failure sentence into both rounded edges the moment one arrived.
        g.DrawString(_flashMessage, font, text, SD.Rectangle.Inflate(_cardRect, -_controlPadding, -_controlPadding), format);
    }

    /// <summary>
    /// <paramref name="color"/> at <paramref name="amount"/> of its own alpha. Exactly the
    /// original colour at 1, so a fully faded-in card paints the same bytes it always did.
    /// </summary>
    private static SD.Color Fade(SD.Color color, double amount)
        => amount >= 1d
            ? color
            : SD.Color.FromArgb((int)Math.Round(color.A * Math.Clamp(amount, 0d, 1d)), color);

    /// <summary>
    /// The thumbnail with <paramref name="blurAmount"/> of the frosted version over it. Both
    /// ends take the plain single-draw path they always did: an identity colour matrix is not
    /// guaranteed to produce identical bytes, and the idle card is pinned by pixel comparison.
    /// </summary>
    private void DrawThumbnail(SD.Graphics g, double blurAmount)
    {
        if (blurAmount >= 1d)
        {
            DrawThumbnail(g, blurred: true);
            return;
        }

        DrawThumbnail(g, blurred: false);
        if (blurAmount > 0d)
            DrawBlurredThumbnailOver(g, blurAmount);
    }

    /// <summary>
    /// What a screen reader is told about a recording card. The duration is left out
    /// entirely when it is unknown — <see cref="VideoThumbnail"/> returns null for an
    /// unreadable file or a GIF with no frame-delay property, and the painted strip draws
    /// nothing in that case, so speaking "0s long" would be a wrong fact rather than a
    /// missing one. The double-click line matches the screenshot card's, and only appears
    /// when double-click actually opens something.
    /// </summary>
    internal static string RecordingDescription(TimeSpan? duration, long sizeBytes, bool canEdit)
    {
        // A size of 0 means the file could not be stat'd, not that the recording is empty.
        // The strip already omits it in that case; saying "0 B" out loud states a wrong
        // fact where leaving it out states a missing one, the same call the duration makes.
        var facts = new List<string> { "Screen recording" };
        if (duration is { } value)
            facts.Add($"{MediaCardStrip.FormatDuration(value)} long");
        if (sizeBytes > 0)
            facts.Add(MediaCardStrip.FormatSize(sizeBytes));
        string edit = canEdit ? "Double-click the preview to edit. " : string.Empty;
        return $"{string.Join(", ", facts)}. "
            + edit
            + "Press Tab to move through actions or Shift+F10 for more actions.";
    }

    private static long MediaFileLength(string? path)
    {
        try
        {
            return path is not null && File.Exists(path) ? new FileInfo(path).Length : 0;
        }
        catch (Exception ex)
        {
            Log.Error($"Could not read the size of {path}", ex);
            return 0;
        }
    }

    /// <summary>
    /// A recording's card carries a camcorder glyph and its duration on the left and the
    /// file size on the right, over a short gradient inside the card's own rounded clip.
    /// Nothing here runs for a screenshot: the screenshot card is unchanged, to the pixel.
    /// </summary>
    private void DrawMediaStrip(SD.Graphics g)
    {
        if (_mediaFilePath is null)
            return;

        SD.Rectangle strip = MediaCardStrip.Bounds(_cardRect, _dpi);
        SD.Rectangle band = MediaCardStrip.GradientBounds(_cardRect, _dpi);
        if (strip.Width <= 0 || strip.Height <= 0)
            return;

        using var clip = GdiPaths.RoundedRect(_cardRect, _cornerRadius);
        GraphicsState state = g.Save();
        try
        {
            g.SetClip(clip, CombineMode.Intersect);
            // Both fills are axis-aligned bands: antialiasing buys nothing and leaves the
            // strip's own top row partly covered, which is a seam of its own.
            g.SmoothingMode = SmoothingMode.None;
            SD.Color scrim = _visuals.MediaStripScrim;
            var lead = new SD.Rectangle(band.Left, band.Top, band.Width, band.Height - strip.Height);
            if (lead.Height > 0)
            {
                // TileFlipXY, not an inflated brush rect, is what kills the wrap hairline a
                // gradient laid on exactly its own bounds leaves. Inflating vertically to
                // dodge it cost the ramp its last two rows of alpha, so the ramp ended at
                // 87 % of the flat scrim and the seam banded by a visible step — the exact
                // thing the ramp exists to prevent.
                //
                // Half a row up, too: a ramp measured on its own bounds is sampled at pixel
                // CENTRES, so its last row lands at (n-0.5)/n of the terminal alpha and the
                // step survives at a quarter of its size. Shifted, the last filled row lands
                // within a few levels of the flat scrim — measured at 0.022 alpha against a
                // 0.045 per-row increment, i.e. half a row rather than a visible step.
                using var gradient = new LinearGradientBrush(
                    new SD.RectangleF(lead.X, lead.Y - 0.5f, lead.Width, lead.Height),
                    SD.Color.FromArgb(0, scrim),
                    scrim,
                    LinearGradientMode.Vertical)
                { WrapMode = WrapMode.TileFlipXY };
                g.FillRectangle(gradient, lead);
            }
            // Flat under the strip, not the tail of one long ramp: the text is centred in the
            // strip's upper half, which on a ramp never reaches the alpha the contrast floor
            // needs over a bright capture.
            using (var flat = new SD.SolidBrush(scrim))
                g.FillRectangle(flat, strip);

            int pad = MediaCardStrip.Padding(_dpi);
            (int runLeft, int runRight) = MediaCardStrip.TextRun(
                strip,
                _buttons.Select(b => b.Bounds),
                pad,
                // The left button column, whether or not this card has an Edit button in
                // it: a recording with no editor behind it otherwise started the camcorder
                // hard against the card edge while the file size kept its inset.
                _controlPadding + _iconSize);
            if (runRight <= runLeft)
                return;

            using var font = ThemePalette.UiFont(ThemePalette.MediaStripLabelPt);
            var flags = WF.TextFormatFlags.SingleLine | WF.TextFormatFlags.NoPadding | WF.TextFormatFlags.VerticalCenter;
            // Only the duration: TextRenderer hard-clips at the rect, so on the smallest card
            // an hour-plus duration lost the right edge of its last digit with no sign that it
            // had. The size is drawn into a rect measured for it exactly, and EndEllipsis on
            // an exact fit trims a character it did not have to.
            WF.TextFormatFlags durationFlags = flags | WF.TextFormatFlags.EndEllipsis;

            int glyphSize = MediaCardStrip.GlyphBox(strip, _dpi);
            SD.Bitmap? glyph = CreateSvgIcon("quick-access-camcorder.svg", glyphSize, _visuals.Glyph);
            int textLeft = runLeft;
            if (glyph is not null && glyph.Width < runRight - runLeft)
            {
                g.DrawImageUnscaled(glyph, textLeft, strip.Top + (strip.Height - glyph.Height) / 2);
                textLeft += glyph.Width + Math.Max(2, pad / 2);
            }

            int textRight = runRight;
            if (_mediaSizeBytes > 0)
            {
                string size = MediaCardStrip.FormatSize(_mediaSizeBytes);
                SD.Size measured = WF.TextRenderer.MeasureText(g, size, font, SD.Size.Empty, flags);
                WF.TextRenderer.DrawText(
                    g,
                    size,
                    font,
                    new SD.Rectangle(runRight - measured.Width, strip.Top, measured.Width, strip.Height),
                    _visuals.Glyph,
                    flags);
                textRight = runRight - measured.Width - pad;
            }

            if (_mediaDuration is { } duration && textRight > textLeft)
            {
                WF.TextRenderer.DrawText(
                    g,
                    MediaCardStrip.FormatDuration(duration),
                    font,
                    new SD.Rectangle(textLeft, strip.Top, textRight - textLeft, strip.Height),
                    _visuals.Glyph,
                    durationFlags);
            }
        }
        finally
        {
            g.Restore(state);
        }
    }

    private void DrawBlurredThumbnailOver(SD.Graphics g, double alpha)
    {
        lock (_previewSync)
        {
            SD.Bitmap? bmp = _blurredPreview;
            if (_previewClosed || bmp is null)
                return;

            using var attributes = new ImageAttributes();
            attributes.SetColorMatrix(new ColorMatrix { Matrix33 = (float)Math.Clamp(alpha, 0d, 1d) });
            // Same reason as CreateBlurred: without it the edge pixels fade toward clear.
            attributes.SetWrapMode(WrapMode.TileFlipXY);
            GraphicsState state = g.Save();
            try
            {
                g.InterpolationMode = InterpolationMode.HighQualityBilinear;
                g.PixelOffsetMode = PixelOffsetMode.Half;
                g.DrawImage(
                    bmp,
                    _thumbRect,
                    0,
                    0,
                    bmp.Width,
                    bmp.Height,
                    SD.GraphicsUnit.Pixel,
                    attributes);
            }
            finally
            {
                g.Restore(state);
            }
        }
    }

    private void DrawThumbnail(SD.Graphics g, bool blurred)
    {
        lock (_previewSync)
        {
            SD.Bitmap? bmp = blurred ? (_blurredPreview ?? _preview) : _preview;
            if (_previewClosed || bmp is null)
                return;

            GraphicsState state = g.Save();
            try
            {
                g.InterpolationMode = blurred ? InterpolationMode.HighQualityBilinear : InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = PixelOffsetMode.Half;
                g.DrawImage(bmp, _thumbRect);
            }
            finally
            {
                g.Restore(state);
            }
        }
    }

    private void DrawButton(SD.Graphics g, ActionButton button, bool hot, bool pressed, double alpha = 1d)
    {
        SD.Color face = pressed ? _visuals.ControlPressed : hot ? _visuals.ControlHover : _visuals.ControlFace;
        SD.Color glyph = Fade(_visuals.Glyph, alpha);

        GraphicsState state = g.Save();
        g.PixelOffsetMode = PixelOffsetMode.Half;
        var shadowBounds = button.Bounds;
        shadowBounds.Offset(0, Math.Max(1, button.Bounds.Height / 18));
        using (var shadowPath = CreateButtonPath(shadowBounds, button.Shape, button.CornerRadius))
        using (var shadow = new SD.SolidBrush(Fade(_visuals.ControlShadow, alpha)))
            g.FillPath(shadow, shadowPath);

        using (var path = CreateButtonPath(button.Bounds, button.Shape, button.CornerRadius))
        {
            using var fill = new SD.SolidBrush(Fade(face, alpha));
            g.FillPath(fill, path);
        }
        g.Restore(state);
        button.Border ??= PopupChrome.RenderHairline(button.Bounds.Size, button.Bounds.Height / 2f,
            _visuals.ControlBorder);
        DrawHairline(g, button.Border, button.Bounds.X, button.Bounds.Y, alpha);

        if (button.Label is not null && button.LabelFont is not null)
        {
            var flags = WF.TextFormatFlags.SingleLine | WF.TextFormatFlags.NoPadding;
            SD.Size labelSize = WF.TextRenderer.MeasureText(g, "Copied", button.LabelFont, SD.Size.Empty, flags);
            int iconWidth = CopyGlyphSize(button.Bounds.Height);
            int gap = Math.Max(4, button.Bounds.Height / 7);
            int contentWidth = iconWidth + gap + labelSize.Width;
            int contentX = button.Bounds.Left + (button.Bounds.Width - contentWidth) / 2;

            int iconY = button.Bounds.Top + (button.Bounds.Height - iconWidth) / 2;
            _copyIcon.Draw(g, new SD.Rectangle(contentX, iconY, iconWidth, iconWidth), glyph, 1.85f);

            var labelBounds = new SD.Rectangle(
                contentX + iconWidth + gap,
                button.Bounds.Top,
                labelSize.Width,
                button.Bounds.Height);
            WF.TextRenderer.DrawText(
                g,
                button.Label,
                button.LabelFont,
                labelBounds,
                glyph,
                flags | WF.TextFormatFlags.VerticalCenter);
            return;
        }

        if (button.Icon is not null)
        {
            int x = button.Bounds.Left + (button.Bounds.Width - button.Icon.Width) / 2;
            int y = button.Bounds.Top + (button.Bounds.Height - button.Icon.Height) / 2;
            DrawGlyph(g, button.Icon, x, y, alpha);
        }
    }

    /// <summary>An icon at <paramref name="alpha"/>; the opaque path is the original draw.</summary>
    private static void DrawGlyph(SD.Graphics g, SD.Bitmap icon, int x, int y, double alpha)
    {
        if (alpha >= 1d)
        {
            g.DrawImageUnscaled(icon, x, y);
            return;
        }

        using var attributes = new ImageAttributes();
        attributes.SetColorMatrix(new ColorMatrix { Matrix33 = (float)Math.Clamp(alpha, 0d, 1d) });
        g.DrawImage(
            icon,
            new SD.Rectangle(x, y, icon.Width, icon.Height),
            0,
            0,
            icon.Width,
            icon.Height,
            SD.GraphicsUnit.Pixel,
            attributes);
    }

    private static GraphicsPath CreateButtonPath(SD.Rectangle bounds, ActionButtonShape shape, int cornerRadius)
    {
        if (shape == ActionButtonShape.Pill)
            return GdiPaths.RoundedRect(bounds, cornerRadius);

        var path = new GraphicsPath();
        path.AddEllipse(bounds);
        return path;
    }

    // Icon rasterization + process-wide cache moved to WinShot.Core.SvgIcons so the pin
    // toolbar shares the exact same assets and rendering; behavior here is unchanged.
    private static SD.Bitmap? CreateSvgIcon(string assetName, int pixelSize, SD.Color color)
        => SvgIcons.Get(assetName, pixelSize, color);

    private void DrawFocus(SD.Graphics g, ActionButton button, double alpha = 1d)
    {
        var bounds = SD.Rectangle.Inflate(button.Bounds, -2, -2);
        using var pen = new SD.Pen(Fade(_visuals.FocusRing, alpha), 1) { DashStyle = DashStyle.Dot };
        using var path = CreateButtonPath(bounds, button.Shape, Math.Max(1, button.CornerRadius - 2));
        g.DrawPath(pen, path);
    }

    private void SetPressed(int index)
    {
        if (_pressedButton == index) return;
        int old = _pressedButton;
        _pressedButton = index;
        if (old >= 0 && old < _buttons.Count) Invalidate(_buttons[old].Bounds);
        if (index >= 0) Invalidate(_buttons[index].Bounds);
    }

    /// <summary>
    /// The screen rectangle the open cards occupy on <paramref name="area"/>, or
    /// <see cref="SD.Rectangle.Empty"/> when none of them are there. The corner toast asks
    /// before placing itself: the card and the toast both default to the working area's
    /// bottom-right with the same 16-DIP inset, and a TopMost toast landing on the card hides
    /// it and eats the first click aimed at Copy or Edit. Read-only — the card's own geometry
    /// is untouched.
    /// </summary>
    internal static SD.Rectangle StackBounds(SD.Rectangle area)
    {
        // Snapshot: a window closing mid-enumeration removes itself from OpenWindows.
        SD.Rectangle union = SD.Rectangle.Empty;
        foreach (FastQuickActionsWindow window in OpenWindows.ToArray())
        {
            if (window.IsDisposed || !window.Visible)
                continue;
            SD.Rectangle bounds = window.Bounds;
            if (bounds.Width <= 0 || bounds.Height <= 0 || !area.IntersectsWith(bounds))
                continue;
            union = union.IsEmpty ? bounds : SD.Rectangle.Union(union, bounds);
        }
        return union;
    }

    /// <summary>
    /// The working area this card was actually placed against. Every caller that needs the
    /// card's monitor mid-motion reads this rather than <c>Screen.FromRectangle(Bounds)</c>:
    /// with monitors stacked above the laptop (negative Y) a card that is sliding in, flying
    /// out or being restacked sits mostly outside its own monitor, and FromRectangle then
    /// answers with the neighbour. Empty only before the first placement.
    /// </summary>
    private SD.Rectangle PlacedWorkingArea
        => _placedWorkingArea.Height > 0 ? _placedWorkingArea : WF.Screen.FromRectangle(Bounds).WorkingArea;

    /// <summary>
    /// Test seam, and the only place a card's monitor is ever chosen. Nothing but tests
    /// assigns this; the hidden-desktop runner is the only place it is safe to, and it
    /// stands in for the whole screen topology while it is pinned (see
    /// <see cref="PlacedOrBirthWorkingArea"/>).
    /// </summary>
    internal static Func<SD.Rectangle>? BirthWorkingAreaProvider;

    /// <summary>The working area a brand-new card is born on.</summary>
    private SD.Rectangle BirthWorkingArea()
    {
        if (BirthWorkingAreaProvider is { } provider)
            return provider();
        if (_settings.Current.OverlayMoveToActiveScreen && _targetWorkingArea is { Width: > 0, Height: > 0 } target)
            return target;
        WF.Screen screen = _settings.Current.OverlayMoveToActiveScreen
            ? WF.Screen.FromPoint(WF.Cursor.Position)
            : WF.Screen.PrimaryScreen ?? WF.Screen.FromPoint(WF.Cursor.Position);
        return screen.WorkingArea;
    }

    /// <summary>
    /// The card's monitor is chosen ONCE, when it is born, and it keeps that monitor — and
    /// so the DPI it was laid out at — for the rest of its life.
    ///
    /// PositionFromSettings runs again on every re-show: the annotate round-trip coming back
    /// through <see cref="ComeBack"/>, "Temporarily hide" being revived by the next capture,
    /// and the DPI re-layout in OnHandleCreated. Re-reading the cursor on each of those made
    /// a card chase the pointer to whatever screen it had wandered to. With the laptop at
    /// 150 % below two 100 % monitors that is the reported bug exactly: capture on a big
    /// screen, annotate, press Done with the pointer back on the laptop, and a card whose
    /// chrome, thumbnail and glyphs were all built at 96 dpi is dropped onto a 144 dpi
    /// screen — two thirds the size it should be, with a stale thumbnail to match. (Worse,
    /// the move fires WM_DPICHANGED, and WinForms then applies the suggested rect to a form
    /// whose painting is all manual, stretching the window around 96-dpi content.)
    ///
    /// "Move Quick Access to active screen" is about which screen a capture APPEARS on, not
    /// about a card following the mouse for the rest of its life.
    /// </summary>
    private SD.Rectangle PlacedOrBirthWorkingArea()
    {
        if (_placedWorkingArea.Height <= 0)
            return BirthWorkingArea();
        // Unless that monitor is gone: undocking between the capture and Done would
        // otherwise place the card on coordinates no screen covers any more, which is an
        // invisible card holding the only copy of a capture. A pinned seam IS the topology,
        // so a synthetic monitor is always live.
        if (BirthWorkingAreaProvider is not null ||
            WF.Screen.AllScreens.Any(s => s.WorkingArea == _placedWorkingArea))
            return _placedWorkingArea;
        return BirthWorkingArea();
    }

    private void PositionFromSettings()
    {
        SD.Rectangle area = PlacedOrBirthWorkingArea();
        _placedWorkingArea = area;
        // Snapshot: a window closing mid-enumeration removes itself from OpenWindows.
        // Cards that are already flying out are skipped: they are still visible and still
        // intersecting, and counting them left an empty slot in the stack for a capture
        // taken while an old card was on its way off screen. A card stepping aside is the
        // same story — Visible only clears when its fade lands 140 ms later — so this
        // agrees with StackedCards() on what is in the corner.
        int offset = OpenWindows.ToArray()
            .Where(w => !ReferenceEquals(w, this) && w.Visible && !w._exitMotionStarted && !w._offScreen && area.IntersectsWith(w.Bounds))
            // Each card's own gutter, the way ReflowOpenWindows sums it. Summing every
            // other card's height with THIS card's gutter agrees only while the whole
            // column shares a DPI.
            .Sum(w => w.Height + QuickAccessOverlayLayout.StackGutter(w._dpi));
        var slot = QuickAccessOverlayLayout.Place(
            area, Size, _settings.Current.OverlayPosition, offset, _dpi);
        // Position the hidden standby handle at frame zero. A second move
        // after ShowWindow would synchronously reposition the shadow, too.
        if ((_standby || _parked) && Motion.AnimationsEnabled())
        {
            _firstSlot = slot;
            Location = QuickAccessOverlayMotion.EnterOrigin(area, new SD.Rectangle(slot, Size),
                _settings.Current.OverlayPosition, QuickAccessOverlayLayout.StackGutter(_dpi));
        }
        else
        {
            _firstSlot = null;
            Location = slot;
        }
        // The card is re-laid-out and re-placed once it learns its monitor's DPI, and that
        // can land after the window is already visible — which would drop the card straight
        // onto its slot and eat the entrance. Re-aim the slide at the new slot instead.
        if (_enterMotionRunning)
            BeginEnterMotion();
    }

    /// <summary>
    /// Slide a short distance inside the chosen monitor. A restack starts
    /// from the current position so it does not rewind an entrance in flight.
    /// </summary>
    private void BeginEnterMotion(SD.Point? from = null)
    {
        if (_exitMotionStarted || _closed || IsDisposed || !IsHandleCreated)
            return;

        SD.Point target = _firstSlot ?? Location;
        if (_firstSlot.HasValue)
        {
            from = Location;
            _firstSlot = null;
        }
        // The working area the card was actually placed against, not one re-derived from
        // Bounds: with monitors stacked above the laptop, Screen.FromRectangle can answer
        // with a different monitor than the one PositionFromSettings chose, and the card
        // then slides in from an edge it was never anchored to.
        SD.Point start = from ?? QuickAccessOverlayMotion.EnterOrigin(
            _placedWorkingArea,
            Bounds,
            _settings.Current.OverlayPosition,
            QuickAccessOverlayLayout.StackGutter(_dpi));
        // Before the early return, not after: a re-aimed entrance that happens to already be
        // standing on its new slot must still drop the tween that is driving it at the old
        // one. A landed card being repositioned has nothing running, so this is a no-op there.
        StopEnterMotion();
        if (start == target)
            return;

        if (Location != start) MoveWithoutActivation(start);
        // The flag, not the handle, is what "an entrance is in flight" reads: with animation
        // turned off Motion.Run applies the end state and calls onDone INLINE, before the
        // caller ever gets a handle to assign — so the handle field stayed non-null forever
        // and every later reposition re-ran the whole entrance.
        _enterTarget = target;
        _enterMotionRunning = true;
        _enterMotion = Motion.Run(
            QuickAccessOverlayMotion.EnterDurationMs,
            QuickAccessOverlayMotion.EaseOutBack,
            eased =>
            {
                if (_exitMotionStarted || _closed || IsDisposed)
                    return;
                MoveWithoutActivation(QuickAccessOverlayMotion.InterpolateUnclamped(start, target, eased));
            },
            () => _enterMotionRunning = false);
    }

    private void StopEnterMotion()
    {
        _enterMotion?.Dispose();
        _enterMotion = null;
        _enterMotionRunning = false;
    }

    /// <summary>
    /// The cards that are actually in the corner stack: alive, not already flying out, and
    /// not held off screen by the annotate editor or by "Temporarily hide". Everything that
    /// acts on "all the cards" reads this one definition — the stack cap, Save all…, Close
    /// all and Temporarily hide, and the gate that decides whether to offer those rows at
    /// all. They disagreed before: the menu hid the batch rows because a card was off
    /// screen, then the handlers reached it anyway and closed the capture the editor was
    /// still writing into.
    /// </summary>
    private static FastQuickActionsWindow[] StackedCards()
        => OpenWindows.ToArray()
            .Where(w => !w.IsDisposed && !w._closed && !w._exitMotionStarted && !w._offScreen)
            .ToArray();

    /// <summary>
    /// Dismisses the oldest cards once the column is full. Through <see cref="Close"/>, so
    /// they fly out and the rest restack exactly as a manual close does, and so the history
    /// entry and the recently-closed stack still run. The auto-close *action* does not: the
    /// close path stops that timer, and a card evicted to make room was never idle long
    /// enough to have earned it.
    /// </summary>
    private void TrimStackToCapacity()
    {
        SD.Rectangle area = _placedWorkingArea;
        if (area.Height <= 0)
            return;

        int capacity = QuickAccessOverlayLayout.StackCapacity(
            area, Size, _settings.Current.OverlayPosition, _dpi);
        if (_standby || OpenWindows.Count <= capacity) return;
        var stacked = StackedCards().Where(w => w._placedWorkingArea == area).ToList();
        for (int i = 0; i < stacked.Count - capacity; i++)
            stacked[i].Close();
    }

    private void BeginExitMotion()
    {
        if (_exitMotionStarted || _closed || IsDisposed)
            return;

        _exitMotionStarted = true;
        StopEnterMotion();
        // The step-aside / come-back fade too: it was the one card tween nothing took over,
        // so a card evicted by the stack cap while it was fading back in had two loops
        // writing Opacity every frame — the 140 ms fade brightening it and the 360 ms flight
        // dimming it — and the card visibly brightened back to full strength in the middle
        // of leaving. Stopping it cancels its final frame, so the flight starts from the
        // card's real resting opacity rather than from wherever the fade had reached.
        StopStepAsideMotion();
        if (!_offScreen)
            Opacity = _fullOpacity;
        StopStackMotionTimer();
        StopAutoCloseTimer();
        HideActionTooltip();
        if (_overflowMenu.Visible)
            _overflowMenu.Close();

        SD.Point start = Location;
        SD.Point target = QuickAccessOverlayMotion.ExitTarget(
            PlacedWorkingArea,
            Bounds,
            _settings.Current.OverlayPosition);
        double startingOpacity = Opacity;
        // Closing can finish synchronous work before the message loop paints again.
        // Start the flight on its first delivered frame so that work cannot eat the slide.
        var flight = new Stopwatch();
        _exitMotionTimer = new FrameTimer();
        _exitMotionClock = WinShot.Core.Motion.Acquire();
        _exitMotionTimer.Tick += (_, _) =>
        {
            if (IsDisposed)
            {
                StopExitMotionTimer();
                return;
            }

            if (!flight.IsRunning) flight.Start();
            double progress = Math.Clamp(
                flight.Elapsed.TotalMilliseconds / QuickAccessOverlayMotion.ExitDurationMs,
                0d,
                1d);
            MoveWithoutActivation(QuickAccessOverlayMotion.Interpolate(
                start,
                target,
                QuickAccessOverlayMotion.EaseInOutSine(progress)));
            Opacity = Math.Max(0.02d, startingOpacity * QuickAccessOverlayMotion.ExitOpacity(progress));
            if (progress < 1d)
                return;

            StopExitMotionTimer();
            Hide();
            _allowImmediateClose = true;
            Close();
        };
        _exitMotionTimer.Start();
    }

    /// <summary>
    /// Re-slots every card in the corner after one leaves. The cards are exactly
    /// <see cref="StackedCards"/> — a card fading out for the annotate hand-off or for
    /// "Temporarily hide" is neither moved nor given a slot, which is the same call
    /// PositionFromSettings makes and stops a close landing inside that 140 ms fade from
    /// leaving a gap in the column.
    /// </summary>
    private static void ReflowOpenWindowsAnimated()
    {
        var offsets = new Dictionary<SD.Rectangle, int>();
        long started = Stopwatch.GetTimestamp();
        foreach (FastQuickActionsWindow window in StackedCards().Where(w => w.Visible))
        {
            // The area the card was placed against, never one re-derived from Bounds: a card
            // mid-entrance sits a full card-height outside its own monitor, so
            // Screen.FromRectangle answers with the monitor below and the restack lands the
            // card on the wrong screen. Same reason BeginEnterMotion reads it.
            SD.Rectangle workingArea = window.PlacedWorkingArea;
            offsets.TryGetValue(workingArea, out int offset);
            SD.Point target = QuickAccessOverlayLayout.Place(
                workingArea,
                window.Size,
                window._settings.Current.OverlayPosition,
                offset,
                window._dpi);
            window.BeginStackMotion(target, started);
            offsets[workingArea] = offset + window.Height + QuickAccessOverlayLayout.StackGutter(window._dpi);
        }
    }

    private void BeginStackMotion(SD.Point target, long started)
    {
        StopStackMotionTimer();
        if (_exitMotionStarted || _closed || IsDisposed)
            return;
        // A card still sliding in owns its own motion. Stopping the entrance here dropped it
        // wherever the slide had reached and restacked from there, so pinning one card threw
        // away the arrival of the next. Re-aim the entrance at the new slot instead — the
        // same handover PositionFromSettings does when the card learns its monitor's DPI.
        if (_enterMotionRunning)
        {
            // Continue from the current frame to avoid a jump.
            SD.Point current = Location;
            Location = target;
            BeginEnterMotion(current);
            return;
        }
        StopEnterMotion();
        if (Location == target)
            return;
        if (!WinShot.Core.Motion.AnimationsEnabled())
        {
            Location = target;
            return;
        }

        SD.Point start = Location;
        _stackMotionTimer = new FrameTimer();
        _stackMotionClock = WinShot.Core.Motion.Acquire();
        _stackMotionTimer.Tick += (_, _) =>
        {
            if (_exitMotionStarted || _closed || IsDisposed)
            {
                StopStackMotionTimer();
                return;
            }

            double progress = Math.Clamp(
                Stopwatch.GetElapsedTime(started).TotalMilliseconds / QuickAccessOverlayMotion.RestackDurationMs,
                0d,
                1d);
            MoveWithoutActivation(QuickAccessOverlayMotion.Interpolate(
                start,
                target,
                QuickAccessOverlayMotion.EaseOutCubic(progress)));
            if (progress >= 1d)
            {
                MoveWithoutActivation(target);
                StopStackMotionTimer();
            }
        };
        _stackMotionTimer.Start();
    }

    private void StopExitMotionTimer()
    {
        _exitMotionTimer?.Stop();
        _exitMotionTimer?.Dispose();
        _exitMotionTimer = null;
        _exitMotionClock?.Dispose();
        _exitMotionClock = null;
    }

    private void StopStackMotionTimer()
    {
        _stackMotionTimer?.Stop();
        _stackMotionTimer?.Dispose();
        _stackMotionTimer = null;
        _stackMotionClock?.Dispose();
        _stackMotionClock = null;
    }

    private void MoveWithoutActivation(SD.Point point)
    {
        const uint flags = 0x0001 | 0x0004 | 0x0010 | 0x0200; // NOSIZE, NOZORDER, NOACTIVATE, NOOWNERZORDER
        if (!IsHandleCreated ||
            !SetWindowPos(Handle, IntPtr.Zero, point.X, point.Y, 0, 0, flags))
        {
            Location = point;
        }
    }

    private void BuildOverflowMenu()
    {
        _overflowMenu.AccessibleName = "More capture actions";
        _overflowMenu.SuspendLayout();
        try
        {
            AddMenuRows(_overflowMenu, QuickActionsMenu.Rows(
                mediaFile: _mediaFilePath is not null,
                canEdit: _mediaCanEdit,
                canShare: TryIsShareSupported(),
                canBlip: TryIsBlipInstalled()));
        }
        finally { _overflowMenu.ResumeLayout(false); }
        // The pre-show measurement can be a few pixels off; correct once the real size
        // is known, so the menu never ends up sitting over the thumbnail.
        _overflowMenu.Opened += (_, _) =>
        {
            SD.Point corrected = OverflowMenuOrigin(_overflowMenu.Size);
            if (_overflowMenu.Location != corrected)
                _overflowMenu.Location = corrected;
        };
        _overflowMenu.Opening += (_, _) =>
        {
            ScaleOverflowMenu();
            // Visible, not merely open: a card held off screen by the editor is not part of
            // the stack these rows act on, so advertising them over it reads as a lie.
            bool stacked = StackedCards().Length > 1;
            foreach (WF.ToolStripItem item in _overflowMenu.Items)
            {
                if (item is QuickActionMenuItem row && QuickActionsMenu.NeedsAStack(row.Id))
                    row.Visible = stacked;
            }
            SetHovering(true);
            PauseAutoCloseTimer();
        };
        _overflowMenu.Closed += (_, _) =>
        {
            if (!ClientRectangle.Contains(PointToClient(WF.Cursor.Position)))
            {
                if (_hovering)
                    SetHovering(false);
                else
                    ResumeAutoCloseTimer();
            }
            else
            {
                SetHovering(true);
                PauseAutoCloseTimer();
            }
        };
    }

    /// <summary>
    /// Opens the menu beside the card, on the card's own monitor. Letting WinForms place
    /// it from a card-relative point put it on the primary monitor when the card sat on a
    /// screen above this one, and over the thumbnail besides.
    /// </summary>
    private void ShowOverflowMenu()
    {
        SetHovering(true);
        ScaleOverflowMenu();
        _overflowMenu.Show(OverflowMenuOrigin(_overflowMenu.GetPreferredSize(SD.Size.Empty)),
            WF.ToolStripDropDownDirection.BelowRight);
    }

    /// <summary>Sizes the menu for the monitor the card is on, where it opens. Before this it
    /// kept 100% rows and glyphs on every display.</summary>
    private void ScaleOverflowMenu() =>
        _overflowMenu.ApplyScale(RecordingMonitorDpi.ScaleFor(IsHandleCreated
            ? RectangleToScreen(_cardRect)
            : new SD.Rectangle(Left + _cardRect.X, Top + _cardRect.Y, _cardRect.Width, _cardRect.Height)));

    private SD.Point OverflowMenuOrigin(SD.Size menuSize) =>
        QuickActionsMenu.MenuOrigin(
            RectangleToScreen(_cardRect),
            menuSize,
            WF.Screen.FromRectangle(RectangleToScreen(_cardRect)).WorkingArea);

    // Probed once per process. Neither answer changes while WinShot runs, and both were
    // costing every capture: the WinRT share contract has to activate, and the Blip probe
    // stats every directory on PATH.
    private static bool? _shareSupported;
    private static bool? _blipInstalled;

    private static bool TryIsShareSupported()
    {
        if (_shareSupported is { } cached)
            return cached;
        try
        {
            return (_shareSupported = HistoryShareService.IsWindowsShareSupported()).Value;
        }
        catch (Exception ex)
        {
            // The share contract is unavailable on some Server editions; the row just drops out.
            Log.Error("Windows share support probe failed", ex);
            return (_shareSupported = false).Value;
        }
    }

    private void AddMenuRows(WF.ToolStrip menu, IEnumerable<QuickActionsMenu.Row> rows)
    {
        foreach (var row in rows)
        {
            if (row.Id == QuickActionsMenu.Separator)
            {
                menu.Items.Add(new WF.ToolStripSeparator());
                continue;
            }

            string id = row.Id;
            string label = row.Text;
            var item = new QuickActionMenuItem(id, label, () => RunMenuAction(id, label));
            if (row.Shortcut.Length > 0)
            {
                item.ShortcutKeyDisplayString = row.Shortcut;
                item.ShowShortcutKeys = true;
            }
            if (row.Children is { Count: > 0 } children)
            {
                // Its own QuickActionsContextMenu so the submenu gets the same rounded
                // chrome and row drawing as the menu it hangs off.
                var submenu = new QuickActionsContextMenu();
                AddMenuRows(submenu, children);
                item.DropDown = submenu;
            }
            menu.Items.Add(item);
        }
    }

    private static bool TryIsBlipInstalled()
    {
        if (_blipInstalled is { } cached)
            return cached;
        try
        {
            return (_blipInstalled = HistoryShareService.IsBlipInstalled()).Value;
        }
        catch (Exception ex)
        {
            Log.Error("Blip install probe failed", ex);
            return (_blipInstalled = false).Value;
        }
    }

    private void RunMenuAction(string id, string label)
    {
        try
        {
            switch (id)
            {
                case QuickActionsMenu.Annotate:
                    RequestEdit();
                    return;
                case QuickActionsMenu.Pin:
                    RequestPin();
                    return;
                case QuickActionsMenu.ExtractText:
                    OcrRequested?.Invoke(this);
                    return;
                case QuickActionsMenu.Background:
                    BackgroundRequested?.Invoke(this);
                    return;
                case QuickActionsMenu.Resize:
                    ResizeImage();
                    return;
                case QuickActionsMenu.Print:
                    QuickActionsMenu.PrintImage(this, _image);
                    return;
                case QuickActionsMenu.Save:
                    _ = SaveCoreAsync(askForDestination: false, closeAfterSave: true);
                    return;
                case QuickActionsMenu.SaveAs:
                    _ = SaveCoreAsync(askForDestination: true, closeAfterSave: true);
                    return;
                case QuickActionsMenu.Open:
                    OpenMediaFile();
                    return;
                case QuickActionsMenu.OpenWith:
                    _ = WithFileAsync(QuickActionsMenu.ShowOpenWith, closeAfter: true, "Couldn't open the capture");
                    return;
                case QuickActionsMenu.ShowInFolder:
                    _ = WithFileAsync(QuickActionsMenu.ShowInExplorer, closeAfter: true, "Couldn't show the capture");
                    return;
                case QuickActionsMenu.MoveToRecycleBin:
                    MoveToRecycleBin();
                    return;
                case QuickActionsMenu.ShareWindows:
                    _ = ShareAsync();
                    return;
                case QuickActionsMenu.ShareBlip:
                    _ = ShareWithBlipAsync();
                    return;
                case QuickActionsMenu.SaveAll:
                    _ = SaveEveryCardAsync();
                    return;
                case QuickActionsMenu.CloseAll:
                    CloseEveryCard();
                    return;
                case QuickActionsMenu.TemporarilyHide:
                    HideEveryCard();
                    return;
                case QuickActionsMenu.Close:
                    Close();
                    return;
                default:
                    if (QuickActionsMenu.TransformFor(id) is { } transform)
                        TransformImage(transform);
                    return;
            }
        }
        catch (Exception ex)
        {
            // The sink for Print…, Resize… and every rotate/flip, none of which said anything
            // when they threw. The row's own label is the title so the toast names what
            // failed instead of "a menu action".
            Log.Error($"Quick-actions menu action '{id}' failed", ex);
            ReportActionFailure($"{label.TrimEnd('…')} didn't finish", ex);
        }
    }

    /// <summary>
    /// Dismisses the whole stack, and says so. There is no confirmation dialog — the row
    /// does not promise one any more — but a click that clears four captures at once has to
    /// name what it did and say they are recoverable, which is what the last line is for.
    /// </summary>
    private void CloseEveryCard()
    {
        SD.Point? anchor = ToastAnchor();
        var cards = StackedCards();
        foreach (FastQuickActionsWindow card in cards)
            card.Close();
        if (cards.Length == 0)
            return;
        // Only the promise we can keep: _historyPath completes as null when the history
        // write threw, and Close discards the capture for good. The toast is the whole
        // affordance for a click that clears the corner, so it must not say "recoverable"
        // over a capture that is not.
        bool allInHistory = cards.All(c => c._historyPath is not null);
        ShowToastAt(
            anchor,
            $"Closed {cards.Length} {(cards.Length == 1 ? "capture" : "captures")}",
            allInHistory
                ? "They are still in your capture history."
                : "Any that reached your capture history are still there.",
            Core.ToastSeverity.Info);
    }

    /// <summary>
    /// Clears the corner without discarding anything. Nothing else on screen says the
    /// captures survived or how to get them back, so the toast is the whole affordance —
    /// it names the count and names the way back.
    /// </summary>
    private void HideEveryCard()
    {
        SD.Point? anchor = ToastAnchor();
        var cards = StackedCards();
        foreach (FastQuickActionsWindow card in cards)
        {
            card.StepAside();
            // Only the cards StepAside actually took off screen. StackedCards() does not
            // filter on Visible, so a card that was constructed but never shown — what an
            // overlay.Show() that threw leaves behind — was flagged anyway, and the next
            // capture's revive loop then faded a card in that nothing ever asked to show.
            if (card._offScreen)
                card._temporarilyHidden = true;
        }
        if (cards.Length == 0)
            return;
        ShowToastAt(
            anchor,
            $"Hid {cards.Length} {(cards.Length == 1 ? "capture" : "captures")}",
            "Your next capture brings them back.",
            Core.ToastSeverity.Info);
    }

    /// <summary>
    /// Rotate/flip the card's bitmap in place. <see cref="SD.Image.RotateFlip"/> swaps
    /// the dimensions on a quarter turn, so only the preview has to be re-rendered.
    /// The card stays open. There is no undo button on the row and there is not going
    /// to be one — Isaiah had it built and removed it.
    /// </summary>
    private async void TransformImage(SD.RotateFlipType transform)
    {
        // Its own catch, not RunMenuAction's. Everything past the await resumes on a
        // continuation outside that try, so with a thumbnail render actually in flight —
        // the case WaitForRenderIdleAsync exists for — a throw here became an unhandled
        // UI-thread exception instead of a message on the card.
        try
        {
            if (!await WaitForRenderIdleAsync()) return;
            _image.RotateFlip(transform);
            OnImageChanged();
        }
        catch (Exception ex)
        {
            Log.Error($"Quick-actions {transform} failed", ex);
            ReportActionFailure("Couldn't rotate the capture", ex);
        }
    }

    /// <summary>
    /// The thumbnail renders on a background thread reading <see cref="_image"/> directly,
    /// and GDI+ locks an image for the duration of an operation — editing it mid-render
    /// throws "Object is currently in use elsewhere". Every pixel edit waits the in-flight
    /// render out first. The wait is awaited rather than blocked: that render finishes by
    /// posting its bitmaps back to this thread, so blocking here would deadlock it.
    /// </summary>
    private async Task<bool> WaitForRenderIdleAsync()
    {
        while (true)
        {
            // Edits may replace or dispose the bitmap. Let outstanding readers
            // finish, including a lazy CF_BITMAP request in the modal drag loop.
            Task? pending = PendingImageUseTask();
            if (pending is null)
                break;
            await pending.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing | ConfigureAwaitOptions.ContinueOnCapturedContext);
            if (_closed || IsDisposed) return false;
        }
        return !_closed && !IsDisposed;
    }

    /// <summary>
    /// Takes the card off screen without discarding the capture: the auto-close timer is
    /// paused rather than run, and nothing is pushed to the recently-closed stack. Used
    /// while the annotate editor is up — opening the editor does not consume the card, so
    /// Copy, Save and drag-out all still apply to whatever comes back — and by the menu's
    /// "Temporarily hide", which is the non-destructive way to clear the corner.
    /// </summary>
    internal void StepAside()
    {
        // _exitMotionStarted too: a card already flying out is gone, and stepping it aside
        // would put the 140 ms fade and the 360 ms flight on Opacity at the same time and
        // then bring a closing card back from the editor. BeginExitMotion guards the other
        // direction; this is the pairing.
        if (_closed || IsDisposed || !Visible || _exitMotionStarted)
            return;

        HideActionTooltip();
        if (_overflowMenu.Visible)
            _overflowMenu.Close();
        SetHovering(false);
        PauseAutoCloseTimer();
        SetShortcutHook(false);
        // Out of the stack the moment the gesture starts, not when the fade lands: the
        // stack cap and the batch rows must not be able to reach it during the ramp.
        _offScreen = true;
        // The card's resting opacity, and only when nothing is already fading it — read
        // BEFORE StopStepAsideMotion clears the flag. A card one frame into ComeBack's
        // 140 ms return fade is still Visible with an Opacity anywhere in 0.02..1, and
        // taking that partial value here made it the card's resting opacity for the life of
        // the process: ComeBack reads _fullOpacity as its fade target, so the card settled
        // at 0.23 and stayed there. Re-annotating inside the return fade, or "Temporarily
        // hide" landing on a card still coming back, both reach it.
        if (!_stepAsideRunning)
            _fullOpacity = Opacity;
        StopEnterMotion();
        StopStepAsideMotion();

        // It dims out where it stands instead of cutting to nothing. Not the exit flight —
        // this card is coming back, and a fly-out reads as "gone". ComeBack fades in over
        // the same QuickMs on EaseOutCubic, so the pair reads as one gesture reversed:
        // leaving eases IN, returning eases OUT.
        double from = Opacity;
        _stepAsideRunning = true;
        _stepAsideMotion = Motion.Run(
            Motion.QuickMs,
            Motion.EaseInCubic,
            eased =>
            {
                if (!_closed && !IsDisposed)
                    Opacity = Math.Max(0.02d, from * (1d - eased));
            },
            () =>
            {
                _stepAsideMotion = null;
                _stepAsideRunning = false;
                if (_closed || IsDisposed)
                    return;
                Visible = false;
                Opacity = _fullOpacity;
            });

        // The column closes over the gap while this card dims, on the restack tween every
        // other departure already uses. Without it the slot the card vacated stayed empty
        // for the whole editor session, and the returning card — placed from a COUNT of the
        // cards still in the corner — was handed a slot another card was already sitting
        // on. Compacting here is what makes that count the free slot again.
        ReflowOpenWindowsAnimated();
    }

    /// <summary>
    /// Brings the card back, in whatever slot is free by then, fading in exactly the way
    /// StepAside faded out — not the arrival slide, which belongs to a capture that just
    /// happened rather than to a card resuming where it left off.
    /// </summary>
    internal void ComeBack()
    {
        if (_closed || IsDisposed)
            return;
        // Nothing to come back from: not off screen, not hidden, not fading. That covers the
        // card that is simply already here, and the card that was never shown at all —
        // ComeBack is a return, not the way a card first reaches the screen, and the editor
        // hand-off can call it on a card whose Show() threw.
        if (!_offScreen && !_temporarilyHidden && !_stepAsideRunning)
            return;

        // The cancel comes BEFORE the Visible check, not after. A card one frame into the
        // 140 ms step-aside fade is still Visible, so the old guard treated it as "nothing
        // to do" and returned — leaving _offScreen set and the fade free to finish hiding
        // it. On the annotate round-trip (StepAside, then the editor closes immediately)
        // nothing ever revived it: only _temporarilyHidden cards are revived by the next
        // capture, so the card was invisible for the life of the process, out of the stack,
        // and still holding its full-size bitmap.
        bool wasHidden = _temporarilyHidden;
        _temporarilyHidden = false;
        _offScreen = false;
        StopStepAsideMotion();
        // And the restack tween, for the same reason. "Temporarily hide" steps every card
        // aside, and each StepAside reflows the cards still visible — so a card can go off
        // screen with a 280 ms tween still aimed at the slot the collapsing column handed
        // it. Nothing stops a WF.Timer when Visible goes false, so a capture taken inside
        // those 280 ms revived the stack, placed each card correctly here, and then had the
        // stale tween write every one of them back onto the same rectangle on the next
        // frame — the pile-up the stack cap exists to prevent, invisible because the cards
        // sit exactly on top of each other.
        StopStackMotionTimer();
        // The count PositionFromSettings sums IS the free slot, because the column is
        // compacted on every departure: a close reflows from FormClosed, and StepAside now
        // reflows too. So the cards still in the corner occupy exactly slots 0..n-1 and this
        // one lands on slot n. Re-running the reflow here instead would re-sort the column
        // into creation order and slide the returning card past its neighbour to do it —
        // motion that says something moved when nothing needed to.
        PositionFromSettings();
        // The editor hands its composed image back on the same turn as this call, and the
        // async preview render lands a frame or two later — without this the card fades in
        // still showing the pre-annotation thumbnail. A temporarily-hidden card is the
        // opposite case: its image did not change while it was away, so its settled bicubic
        // preview and hover blur are still the right pixels, and re-rendering would trade
        // them for a bilinear pass on the next capture's critical path.
        if (!wasHidden)
        {
            RenderFirstPreview();
            // And re-arm the async pass, which is the only thing that puts the bicubic
            // preview and the blurred pair RenderFirstPreview just dropped back. Without
            // this the card kept a null blur — hover painting the sharp thumbnail under a
            // flat tint with no frost at all — and a bilinear thumbnail for the rest of its
            // life, on every ComeBack that does not run through OnImageChanged (Done with
            // nothing drawn, which returns before ImageCommitted fires).
            QueuePreviewLoad();
        }

        // The card's real opacity, remembered by StepAside: a fade cancelled halfway leaves
        // Opacity somewhere in the middle, so reading it here would fade in to that.
        double target = _fullOpacity;
        _stepAsideRunning = true;
        if (!Visible)
        {
            Opacity = 0.02d;
            _returningFromStepAside = true;
            try
            {
                Visible = true;
            }
            finally
            {
                _returningFromStepAside = false;
            }
        }
        // Not while a failure line is up. FlashStatus pauses the auto-close on purpose, so
        // that a hard failure cannot erase itself and take the capture with it a second
        // later; restarting the countdown here did exactly that under the message.
        if (!_flashIsFailure)
            ResumeAutoCloseTimer();
        double from = Opacity;
        _stepAsideMotion = Motion.Run(
            Motion.QuickMs,
            Motion.EaseOutCubic,
            eased =>
            {
                if (!_closed && !IsDisposed)
                    Opacity = Math.Max(0.02d, from + (target - from) * eased);
            },
            () =>
            {
                _stepAsideMotion = null;
                _stepAsideRunning = false;
                if (!_closed && !IsDisposed)
                    Opacity = target;
            });
    }

    private void StopStepAsideMotion()
    {
        _stepAsideMotion?.Dispose();
        _stepAsideMotion = null;
        _stepAsideRunning = false;
    }

    /// <summary>
    /// Takes the editor's composed image. Ownership of <paramref name="replacement"/>
    /// transfers; the thumbnail render in flight is waited out first, because GDI+ locks an
    /// image for the duration of an operation.
    /// </summary>
    internal void ReplaceImageFromEditor(SD.Bitmap replacement)
        => _ = ReplaceImageWhenIdleAsync(replacement);

    /// <summary>Points file actions at the saved clip immediately, while its preview is decoded.</summary>
    internal int? BeginMediaFileUpdate(string newPath)
    {
        if (_closed || IsDisposed) return null;

        _mediaFilePath = newPath;
        _mediaSizeBytes = MediaFileLength(newPath);
        _mediaDuration = null;
        AccessibleDescription = RecordingDescription(_mediaDuration, _mediaSizeBytes, _mediaCanEdit);
        Invalidate();
        return ++_mediaRevision;
    }

    internal async Task CompleteMediaFileUpdateAsync(int revision, SD.Bitmap thumbnail, TimeSpan? duration)
    {
        if (revision != _mediaRevision || !await WaitForRenderIdleAsync() || revision != _mediaRevision)
        {
            thumbnail.Dispose();
            return;
        }

        _mediaDuration = duration;
        AccessibleDescription = RecordingDescription(_mediaDuration, _mediaSizeBytes, _mediaCanEdit);
        ReplaceImage(thumbnail);
    }

    private async Task ReplaceImageWhenIdleAsync(SD.Bitmap replacement)
    {
        try
        {
            if (!await WaitForRenderIdleAsync())
            {
                replacement.Dispose();
                return;
            }
            ReplaceImage(replacement);
        }
        catch (Exception ex)
        {
            // Launched fire-and-forget, so a throw here used to fault an unobserved task and
            // the annotation silently never landed on the card the user is looking at.
            // Deliberately not disposing the replacement here: ReplaceImage may already have
            // made it _image before it threw, and disposing it then would blank the card.
            Log.Error("The editor's image could not be handed back to the card", ex);
            ReportActionFailure("Your annotations didn't reach the card", ex);
        }
    }

    private void ReplaceImage(SD.Bitmap replacement)
    {
        // Callers reach here only after WaitForRenderIdleAsync, so nothing is reading _image.
        SD.Bitmap previous = _image;
        _image = replacement;
        previous.Dispose();
        OnImageChanged();
    }


    /// <summary>
    /// Re-renders the thumbnail and drops every copy of the old pixels: the temp
    /// drag file, and the history file the card was written to on capture. Without
    /// this a drag-out or a Show in folder after a rotate hands back the old image.
    /// </summary>
    private void OnImageChanged()
    {
        _imageVersion++;
        // Synchronously first, then the async pipeline: OnImageChanged is what the editor's
        // handover runs through, and the card is made visible again on the same turn.
        RenderFirstPreview();
        _previewTask = LoadPreviewAsync();
        Invalidate();

        // One writer for the edited pixels. Never return the old history path
        // while the replacement is still being written.
        _dragFileTask = PrepareDragFileAsync();
    }

    private async void ResizeImage()
    {
        try
        {
            var dialog = new WinShot.Editor.ResizeDialog(_image.Width, _image.Height);
            new System.Windows.Interop.WindowInteropHelper(dialog).Owner = Handle;
            if (dialog.ShowDialog() != true)
                return;
            var size = new SD.Size(dialog.ResultWidth, dialog.ResultHeight);
            if (size == _image.Size)
                return;
            if (!await WaitForRenderIdleAsync()) return;
            ReplaceImage(QuickActionsMenu.Resized(_image, size.Width, size.Height));
        }
        catch (Exception ex)
        {
            // Same reason as TransformImage: the resize itself runs after an await.
            Log.Error("Quick-actions resize failed", ex);
            ReportActionFailure("Couldn't resize the capture", ex);
        }
    }

    /// <summary>Runs a shell action that needs a real file, saving one first if the capture has none.</summary>
    private async Task WithFileAsync(Action<string> action, bool closeAfter, string failureTitle)
    {
        try
        {
            string path = _mediaFilePath ?? await EnsureDragFileAsync();
            action(path);
            if (closeAfter && !_closed && !IsDisposed)
                Close();
        }
        catch (Exception ex)
        {
            // "Open with…" and "Show in folder" both need a file on disk, and both used to
            // close or do nothing at all when the save behind them failed — the two cases
            // FriendlyError has exact lines for (a full disk, a save folder that is gone).
            // The await above is long enough for the card to have gone, so the message goes
            // to whichever surface is still there rather than only to the card.
            Log.Error("Quick-actions file action failed", ex);
            ReportActionFailure(failureTitle, ex);
        }
    }

    private async Task ShareWithBlipAsync()
    {
        using var job = App.HoldWorkerJob();
        try
        {
            string path = _mediaFilePath ?? await EnsureDragFileAsync();
            if (_closed || IsDisposed) return;
            switch (HistoryShareService.ShareWithBlip(new[] { path }))
            {
                case BlipShareResult.Opened:
                    Close();
                    return;
                case BlipShareResult.NeedsRestart:
                    ShowCardToast("Blip can't receive shares", "Restart Blip and try again.", Core.ToastSeverity.Error);
                    return;
                default:
                    ShowCardToast("Blip share failed", "The capture was not handed to Blip.", Core.ToastSeverity.Error);
                    return;
            }
        }
        catch (Exception ex)
        {
            // The two switch arms above already say a share failed; a throw out of
            // EnsureDragFileAsync is the same outcome and was the one arriving silently.
            Log.Error("Blip share failed", ex);
            ShowCardToast("Blip share failed", FriendlyError.For(ex), Core.ToastSeverity.Error);
        }
    }

    /// <summary>The app's one toast, anchored to this card when there is still a card to
    /// anchor to. Severity is always passed rather than left at Info — an info glyph on
    /// "Save failed" looks exactly like the "Copied" confirmation.</summary>
    private void ShowCardToast(string title, string message, Core.ToastSeverity severity)
        => ShowToastAt(ToastAnchor(), title, message, severity);

    /// <summary>
    /// Through App, not a bare `new ToastWindow(...).Show()`: that is where the
    /// dispose-on-throw guard and the tray-balloon fallback live, and a failure is exactly
    /// the message that must not go quiet when a window won't create. Static and
    /// anchor-first so the batch rows can read the anchor before they close the cards.
    /// </summary>
    private static void ShowToastAt(SD.Point? anchor, string title, string message, Core.ToastSeverity severity)
    {
        try
        {
            App.Toast(title, message, anchor, severity: severity);
        }
        catch (Exception ex)
        {
            Log.Error("Card toast failed", ex);
        }
    }

    /// <summary>
    /// Where a toast about this card should point, or null for the corner. The card is asked
    /// only while it is alive: every caller sits after an await — the share sheet's own error
    /// callback arrives whenever Windows gets round to preparing the files — and
    /// RectangleToScreen forces a handle, which throws ObjectDisposedException on a card the
    /// auto-close timer already took. That threw out of ShowCardToast's first line, so its
    /// catch swallowed the very failure the toast exists to report. The corner placement is
    /// where a message about a card that is gone belongs anyway.
    /// </summary>
    internal SD.Point? ToastAnchor()
    {
        if (_closed || IsDisposed)
            return null;

        SD.Rectangle card = RectangleToScreen(_cardRect);
        // ToastWindow.Place centres on the anchor, so the card's left edge hung the toast off
        // to one side of the surface it is about.
        return new SD.Point(card.Left + (card.Width / 2), card.Top);
    }

    private async Task ShareAsync()
    {
        using var job = App.HoldWorkerJob();
        try
        {
            string path = _mediaFilePath ?? await EnsureDragFileAsync();
            if (_closed || IsDisposed) return;
            HistoryShareService.ShowWindowsShare(
                Handle,
                new[] { path },
                ex =>
                {
                    Log.Error("Windows share failed", ex);
                    ShowCardToast("Share failed", FriendlyError.For(ex), Core.ToastSeverity.Error);
                });
        }
        catch (Exception ex)
        {
            Log.Error("Share failed", ex);
            ShowCardToast("Share failed", FriendlyError.For(ex), Core.ToastSeverity.Error);
        }
    }

    /// <summary>
    /// Trashes the capture's file and closes the card. A capture that was never
    /// written to disk has nothing to trash, so this is just a discard.
    /// </summary>
    private void MoveToRecycleBin()
    {
        string? path = _mediaFilePath ?? _historyPath;
        if (QuickActionsMenu.FileReady(path))
        {
            try
            {
                QuickActionsMenu.SendToRecycleBin(path!);
                _historyPath = _mediaFilePath is null ? null : _historyPath;
            }
            catch (Exception ex)
            {
                // The card deliberately stays open on a failed delete — the capture is still
                // there — but staying open silently is indistinguishable from a click that
                // missed. It says why it is still here.
                Log.Error($"Failed to recycle {path}", ex);
                ReportActionFailure("Couldn't move the capture to the Recycle Bin", ex);
                return;
            }
        }
        Close();
    }

    private void StartAutoCloseTimer()
    {
        int seconds = Math.Max(0, _settings.Current.OverlayAutoCloseSeconds);
        if (!_settings.Current.OverlayAutoClose || seconds <= 0)
            return;
        _autoCloseRemainingMs = (int)Math.Min(int.MaxValue, seconds * 1000L);
        ResumeAutoCloseTimer();
    }

    private void PauseAutoCloseTimer()
    {
        if (_autoCloseTimer is null || !_autoCloseTimer.Enabled)
            return;
        _autoCloseRemainingMs = (int)Math.Clamp(_autoCloseDueTick - Environment.TickCount64, 1, int.MaxValue);
        _autoCloseTimer.Stop();
    }

    private void ResumeAutoCloseTimer()
    {
        if (_autoCloseRemainingMs <= 0 || _closed || IsDisposed)
            return;
        _autoCloseTimer ??= CreateAutoCloseTimer();
        _autoCloseTimer.Interval = Math.Max(1, _autoCloseRemainingMs);
        _autoCloseDueTick = Environment.TickCount64 + _autoCloseRemainingMs;
        _autoCloseTimer.Start();
    }

    private WF.Timer CreateAutoCloseTimer()
    {
        var timer = new WF.Timer();
        timer.Tick += async (_, _) =>
        {
            timer.Stop();
            _autoCloseRemainingMs = 0;
            await RunAutoCloseActionAsync();
        };
        return timer;
    }

    private void StopAutoCloseTimer()
    {
        _autoCloseTimer?.Stop();
        _autoCloseTimer?.Dispose();
        _autoCloseTimer = null;
        _autoCloseRemainingMs = 0;
    }

    private async Task RunAutoCloseActionAsync()
    {
        string action = QuickAccessOverlayLayout.NormalizeAutoCloseAction(_settings.Current.OverlayAutoCloseAction);
        if (_mediaFilePath is not null && action != "copy-close")
        {
            Close(); // the recording is already saved; auto-"save" would just duplicate it
            return;
        }

        switch (action)
        {
            case "copy-close":
                await CopyCoreAsync(keepOpen: false);
                break;
            case "close":
                Close();
                break;
            default:
                await SaveCoreAsync(askForDestination: false, closeAfterSave: true);
                break;
        }
    }

    private async Task WatchHistoryPathAsync(Task<string?> task)
    {
        try
        {
            string? path = await task.ConfigureAwait(false);
            if (path is null) return;

            if (_closed || IsDisposed)
            {
                PushRecentlyClosed(path);
                return;
            }

            try
            {
                BeginInvoke(new Action(() =>
                {
                    _historyPath = path;
                    if (_closed)
                        PushRecentlyClosed(path);
                }));
            }
            catch (InvalidOperationException)
            {
                // The window was disposed between the check above and the BeginInvoke —
                // behave like the closed fast path so restore-last still finds the capture.
                PushRecentlyClosed(path);
            }
        }
        catch (Exception ex)
        {
            Log.Error("Failed to attach history path to overlay", ex);
        }
    }

    private static void PushRecentlyClosed(string path)
    {
        lock (RecentlyClosed)
            RecentlyClosed.Push(path);
    }

    private void DisposeImageWhenUnused()
    {
        Task? pending = PendingImageUseTask();
        if (pending is null || pending.IsCompleted)
        {
            _image.Dispose();
            if (_requestMemoryCleanupOnClose)
                MemoryCleanup.Request();
            return;
        }

        _ = DisposeImageAfterAsync(pending, _image, _requestMemoryCleanupOnClose);
    }

    private Task? PendingImageUseTask()
    {
        var tasks = new List<Task>(5);
        if (_dragFileTask is { IsCompleted: false } file) tasks.Add(file);
        if (_dragReleased is { IsCompleted: false } drag) tasks.Add(drag);
        if (_previewTask is { IsCompleted: false } previewTask) tasks.Add(previewTask);
        if (_releaseAfterTask is { IsCompleted: false } releaseTask) tasks.Add(releaseTask);
        if (_copyTask is { IsCompleted: false } copyTask) tasks.Add(copyTask);

        return tasks.Count switch
        {
            0 => null,
            1 => tasks[0],
            _ => Task.WhenAll(tasks),
        };
    }

    private static async Task DisposeImageAfterAsync(Task pending, SD.Bitmap image, bool requestCleanup)
    {
        try { await pending.ConfigureAwait(false); }
        catch { }
        image.Dispose();
        if (requestCleanup)
            MemoryCleanup.Request();
    }

    private bool PreviewPipelineClosed()
    {
        lock (_previewSync)
            return _previewClosed;
    }

    private void ClosePreviewPipeline()
    {
        SD.Bitmap? preview;
        SD.Bitmap? blurred;
        lock (_previewSync)
        {
            _previewClosed = true;
            preview = _preview;
            blurred = _blurredPreview;
            _preview = null;
            _blurredPreview = null;
        }

        DisposePreviewPair(preview, blurred);
    }

    private void InstallPreviewBitmaps(SD.Bitmap preview, SD.Bitmap blurred)
    {
        SD.Bitmap? oldPreview = null;
        SD.Bitmap? oldBlurred = null;
        bool accepted;
        lock (_previewSync)
        {
            accepted = !_previewClosed && !_closed && !IsDisposed;
            if (accepted)
            {
                oldPreview = _preview;
                oldBlurred = _blurredPreview;
                _preview = preview;
                _blurredPreview = blurred;
                // During OLE the visible ghost is detached. Invalidate only
                // the cached preparation so the next drag gets the new pixels.
                _dragPrepared = false;
            }
        }

        if (!accepted)
        {
            DisposePreviewPair(preview, blurred);
            return;
        }

        DisposePreviewPair(oldPreview, oldBlurred);
        if ((_dragArmed || Visible) && !_dragging) PrepareDragGhost();
        if (!_closed && !IsDisposed)
            Invalidate();
    }

    private static void DisposePreviewPair(SD.Bitmap? preview, SD.Bitmap? blurred)
    {
        preview?.Dispose();
        if (!ReferenceEquals(blurred, preview))
            blurred?.Dispose();
    }

    /// <summary>
    /// The sharp preview, rendered inline before the card is ever on screen. The async
    /// pipeline still produces the blurred pair and every re-render after a pixel edit —
    /// but its two thread hops land on exactly the frames the eye is following after a
    /// capture, so without this the card is a flat dark rectangle for a beat and then the
    /// picture pops in. One downscale of a bitmap already in memory; ~1 ms at 192x120.
    /// </summary>
    private void RenderFirstPreview()
    {
        if (!_loadPreview || _closed || IsDisposed)
            return;

        _dragPrepared = false;
        SD.Bitmap? preview = null;
        try
        {
            preview = CreatePreviewBitmap(_image, _thumbRect.Width, _thumbRect.Height, fast: true);
            SD.Bitmap? old;
            SD.Bitmap? oldBlurred;
            lock (_previewSync)
            {
                if (_previewClosed)
                    return;
                old = _preview;
                oldBlurred = _blurredPreview;
                _preview = preview;
                preview = null;
                // The blur goes with it, rather than being left pointing at a bitmap built
                // from the PREVIOUS image. ComeBack calls this synchronously so the card
                // fades in already holding the annotated picture — but with the pointer
                // still over the card, DrawBlurredThumbnailOver painted the stale
                // pre-annotation blur over the top of it until the async pass landed. Null
                // falls back to the fresh sharp preview until the pipeline catches up.
                _blurredPreview = null;
            }
            // The same bitmap can be installed as both when the pipeline never ran, which
            // is exactly the double-dispose DisposePreviewPair exists to swallow.
            DisposePreviewPair(old, oldBlurred);
        }
        catch (Exception ex)
        {
            Log.Error("Failed to render the first overlay thumbnail", ex);
        }
        finally
        {
            preview?.Dispose();
        }
    }

    private async Task LoadPreviewAsync()
    {
        SD.Bitmap? preview = null;
        SD.Bitmap? blurred = null;
        try
        {
            int w = _thumbRect.Width, h = _thumbRect.Height;
            // A rotate/flip/resize starts a fresh render; drop whatever the previous
            // one produces so it cannot repaint the card with the old pixels.
            int version = _imageVersion;
            SD.Bitmap source = _image;
            (preview, blurred) = await Task.Run(() =>
            {
                var p = CreatePreviewBitmap(source, w, h);
                var b = CreateBlurred(p);
                return (p, b);
            }).ConfigureAwait(false);

            if (_closed || IsDisposed || PreviewPipelineClosed() || version != _imageVersion)
            {
                return;
            }

            Invoke(new Action(() => InstallPreviewBitmaps(preview, blurred)));
            preview = null;
            blurred = null;
        }
        catch (Exception) when (_closed || IsDisposed || PreviewPipelineClosed())
        {
            // Closing the window can destroy its handle while the background render completes.
        }
        catch (Exception ex)
        {
            Log.Error("Failed to load fast overlay thumbnail", ex);
        }
        finally
        {
            DisposePreviewPair(preview, blurred);
        }
    }

    /// <summary>
    /// <paramref name="fast"/> is the synchronous first pass: bicubic cost scales with the
    /// SOURCE, so a fullscreen 4K grab spent ~42 ms of UI thread on a downscale the async
    /// pass immediately redoes anyway. Bilinear is a few ms, and the bicubic version lands
    /// a frame or two later without anybody seeing the difference.
    /// </summary>
    private static SD.Bitmap CreatePreviewBitmap(SD.Bitmap image, int width, int height, bool fast = false)
    {
        var preview = new SD.Bitmap(width, height, PixelFormat.Format32bppPArgb);
        lock (image)
        {
            double scale = Math.Max(width / (double)Math.Max(1, image.Width), height / (double)Math.Max(1, image.Height));
            float sourceWidth = (float)(width / scale);
            float sourceHeight = (float)(height / scale);
            float sourceX = (image.Width - sourceWidth) / 2f;
            float sourceY = (image.Height - sourceHeight) / 2f;
            // GDI+ converts the entire ARGB source even for a tiny bilinear draw.
            // Sample the locked rows directly for the synchronous first frame.
            var format = image.PixelFormat;
            if (fast && format is PixelFormat.Format32bppArgb or PixelFormat.Format32bppPArgb or PixelFormat.Format32bppRgb)
            {
                var src = image.LockBits(new SD.Rectangle(SD.Point.Empty, image.Size), ImageLockMode.ReadOnly, format);
                try
                {
                    var dst = preview.LockBits(new SD.Rectangle(0, 0, width, height), ImageLockMode.WriteOnly, preview.PixelFormat);
                    try { BitmapRows.ScalePreview(src, dst, sourceX, sourceY, sourceWidth, sourceHeight); }
                    finally { preview.UnlockBits(dst); }
                    return preview;
                }
                finally { image.UnlockBits(src); }
            }
            using var g = SD.Graphics.FromImage(preview);
            g.CompositingMode = CompositingMode.SourceCopy;
            g.CompositingQuality = CompositingQuality.HighSpeed;
            g.InterpolationMode = fast ? InterpolationMode.Bilinear : InterpolationMode.HighQualityBicubic;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.SmoothingMode = SmoothingMode.None;
            g.DrawImage(
                image,
                new SD.Rectangle(0, 0, width, height),
                sourceX,
                sourceY,
                sourceWidth,
                sourceHeight,
                SD.GraphicsUnit.Pixel);
        }
        return preview;
    }

    /// <summary>Cheap frosted blur: downscale to ~1/12 then upscale with bilinear smoothing.</summary>
    /// <remarks>
    /// Both passes mirror the image at its edges. GDI+ blends a resampled image's outer pixels
    /// with transparent by default, and blown back up twelve times that half-pixel became a
    /// band about six pixels wide that let the dark card fill through, so hovering drew a
    /// heavy dark border around the capture that the sharp card does not have.
    /// </remarks>
    internal static SD.Bitmap CreateBlurred(SD.Bitmap src)
    {
        int dw = Math.Max(1, src.Width / 12);
        int dh = Math.Max(1, src.Height / 12);
        using var mirror = new ImageAttributes();
        mirror.SetWrapMode(WrapMode.TileFlipXY);
        using var small = new SD.Bitmap(dw, dh, PixelFormat.Format32bppPArgb);
        using (var g = SD.Graphics.FromImage(small))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBilinear;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.DrawImage(src, new SD.Rectangle(0, 0, dw, dh), 0, 0, src.Width, src.Height, SD.GraphicsUnit.Pixel, mirror);
        }

        var blurred = new SD.Bitmap(src.Width, src.Height, PixelFormat.Format32bppPArgb);
        using (var g = SD.Graphics.FromImage(blurred))
        {
            g.InterpolationMode = InterpolationMode.HighQualityBilinear;
            g.PixelOffsetMode = PixelOffsetMode.Half;
            g.DrawImage(small, new SD.Rectangle(0, 0, src.Width, src.Height), 0, 0, dw, dh, SD.GraphicsUnit.Pixel, mirror);
        }
        return blurred;
    }

    private void OnOverlayKeyDown(object? sender, WF.KeyEventArgs e)
    {
        bool ctrl = e.Control;
        bool alt = e.Alt;
        if (e.KeyCode == WF.Keys.Tab && !ctrl && !alt)
        {
            SetHovering(true);
            // Tab wants the hover chrome so the focus ring has something to sit on; it is
            // not the pointer arriving, and no MouseLeave is coming to pair with it. A
            // WH_KEYBOARD_LL hook is serviced on the installing thread's message queue, so
            // one left installed for the life of a card (auto-close is off by default) turns
            // any UI-thread stall into a system-wide keystroke hitch.
            if (!ClientRectangle.Contains(PointToClient(WF.Cursor.Position)))
                SetShortcutHook(false);
            int direction = e.Shift ? -1 : 1;
            _focusedButton = (_focusedButton + direction + _buttons.Count) % _buttons.Count;
            Invalidate();
            AccessibilityNotifyClients(WF.AccessibleEvents.Focus, _focusedButton);
            e.Handled = true;
            e.SuppressKeyPress = true;
            return;
        }
        if ((e.KeyCode == WF.Keys.Enter || e.KeyCode == WF.Keys.Space) && e.Modifiers == WF.Keys.None && _focusedButton >= 0)
        {
            _buttons[_focusedButton].Action();
            e.Handled = true;
            e.SuppressKeyPress = true;
            return;
        }
        if ((e.KeyCode == WF.Keys.Apps || (e.KeyCode == WF.Keys.F10 && e.Shift)) && !ctrl && !alt)
        {
            ShowOverflowMenu();
            e.Handled = true;
            return;
        }

        switch (e.KeyCode)
        {
            case WF.Keys.C when ctrl:
                CopyAsync(keepOpen: alt);
                e.Handled = true;
                break;
            case WF.Keys.C when e.Modifiers == WF.Keys.None:
                CopyAsync(keepOpen: true); // preserve the legacy single-key action
                e.Handled = true;
                break;
            case WF.Keys.S when ctrl || e.Modifiers == WF.Keys.None:
                SaveFromInput();
                e.Handled = true;
                break;
            case WF.Keys.E when ctrl || e.Modifiers == WF.Keys.None:
                RequestEdit();
                e.Handled = true;
                break;
            case WF.Keys.W when ctrl:
            case WF.Keys.Escape when e.Modifiers == WF.Keys.None:
                Close();
                e.Handled = true;
                break;
            case WF.Keys.P when e.Modifiers == WF.Keys.None:
                RequestPin();
                e.Handled = true;
                break;
            case WF.Keys.O when e.Modifiers == WF.Keys.None:
                OcrRequested?.Invoke(this);
                e.Handled = true;
                break;
            case WF.Keys.B when e.Modifiers == WF.Keys.None:
                BackgroundRequested?.Invoke(this);
                e.Handled = true;
                break;
        }
    }

    private bool _doublePress;
    private bool _lastClickOnBody;

    private void OnOverlayMouseDown(object? sender, WF.MouseEventArgs e)
    {
        if (_exitMotionStarted || _closed) return;
        // WinForms reports WM_LBUTTONDBLCLK on the second DOWN. Its corresponding
        // WM_LBUTTONUP normally carries Clicks == 1. Defer the action until release
        // so the normal drag threshold can still claim either press.
        _doublePress = e.Button == WF.MouseButtons.Left && e.Clicks == 2;
        if (e.Button != WF.MouseButtons.Left) _lastClickOnBody = false;
        // Before the menu, not only on the left button. The menu's rows advertise a whole
        // shortcut column — Ctrl+S, Ctrl+W, Ctrl+E, P, O — and the hover hook claims almost
        // none of them: they run through the card's own KeyDown, which needs focus. Opening
        // the menu without taking focus first meant dismissing it handed activation back to
        // whatever was foreground, so every chord the user had just read did nothing to the
        // card. A right-click on the card is as deliberate as a left-click.
        Activate();
        Focus();

        if (e.Button == WF.MouseButtons.Right)
        {
            ShowOverflowMenu();
            return;
        }
        if (e.Button != WF.MouseButtons.Left) return;

        // A press on a button arms the drag too. The buttons sit on top of the thumbnail,
        // so a drag that happened to start over Copy did nothing at all — the user had to
        // aim for the bare image between them. Now the press only decides what a release
        // without travel does: run the button it started on, or nothing on the body.
        if (_dragging || !ClientRectangle.Contains(e.Location)) return;
        if (_enterMotionRunning)
        {
            StopEnterMotion();
            _settleOnRelease = true;
        }
        SetPressed(_hovering ? HitTestButton(e.Location) : -1);
        _ = EnsureDragFileAsync();
        _dragArmed = true;
        _dragStart = e.Location;
        PrepareDragGhost();
    }

    private void SettleAfterPress()
    {
        if (!_settleOnRelease) return;
        _settleOnRelease = false;
        if (!_closed && !_exitMotionStarted && IsHandleCreated)
            MoveWithoutActivation(_enterTarget);
    }

    private void OnOverlayMouseMove(object? sender, WF.MouseEventArgs e)
    {
        if (_dragging) return;
        DismissStatusFlashOnPointerMove();
        if (!_hovering)
            SetHovering(true);
        // Every move on the card is fresh evidence the user is attending to it, which is
        // what keeps its shortcuts able to outrank the foreground app. See ShortcutsAreArmed.
        ArmShortcuts();
        SetHover(HitTestButton(e.Location));

        if (!_dragArmed || e.Button != WF.MouseButtons.Left) return;
        if (Math.Abs(e.X - _dragStart.X) < WF.SystemInformation.DragSize.Width / 2 &&
            Math.Abs(e.Y - _dragStart.Y) < WF.SystemInformation.DragSize.Height / 2)
            return;

        _dragArmed = false;
        _lastClickOnBody = false;
        // The drag owns the press now: the button it started on must not run on release,
        // and its hover tooltip must not open over the ghost — the tooltip timer keeps
        // ticking inside DoDragDrop's modal pump.
        SetPressed(-1);
        SetHover(-1);
        bool keepOpen = IsAltDown();
        WF.DragDropEffects result = WF.DragDropEffects.None;
        DragPreview? ghost = ShowDragGhost(PointToScreen(e.Location));
        // The modal pump can close the card. Keep the ghost alive until OLE returns.
        if (ghost is not null) _dragPreview = null;
        double previousOpacity = Opacity;
        nint mouseHook = 0;
        void Track(object? sender, EventArgs args) => ghost?.MoveToCursor();
        nint OnMouse(int code, nint message, nint data)
        {
            // MSLLHOOKSTRUCT begins with POINT. Read only those two integers.
            if (code >= 0 && message == 0x0200)
                ghost?.MoveTo(new SD.Point(Marshal.ReadInt32(data), Marshal.ReadInt32(data, 4)));
            return CallNextHookEx(0, code, message, data);
        }
        try
        {
            using var data = CreateDeferredDragData();
            GiveFeedback += Track;
            QueryContinueDrag += Track;
            using var follow = new WF.Timer { Interval = 16 };
            follow.Tick += Track;
            follow.Start();
            _dragging = true;
            Opacity = 0.35;
            if (ghost is not null)
            {
                _dragMouseProc = OnMouse;
                mouseHook = SetWindowsHookExW(14 /* WH_MOUSE_LL */, _dragMouseProc, GetModuleHandleW(null), 0);
                if (mouseHook == 0) _dragMouseProc = null; // OLE callbacks and timer still track.
            }
            Invalidate();
            Update();
            result = DoDragDrop(data, WF.DragDropEffects.Copy);
        }
        catch (Exception ex)
        {
            Log.Error("Thumbnail drag-out failed", ex);
            if (!_closed && !IsDisposed)
                ReportActionFailure("Couldn't drag the capture out", ex);
        }
        finally
        {
            if (mouseHook != 0) UnhookWindowsHookEx(mouseHook);
            _dragMouseProc = null;
            _dragging = false;
            GiveFeedback -= Track;
            QueryContinueDrag -= Track;
            ghost?.Hide();
            if (_closed || IsDisposed)
                ghost?.Dispose();
            else
            {
                if (ghost is not null) _dragPreview = ghost;
                // A sharper preview may have arrived while OLE held the ghost.
                if (!_dragPrepared && !_exitMotionStarted && !Disposing) PrepareDragGhost();
                if (!_exitMotionStarted && !Disposing) Opacity = previousOpacity;
                Invalidate();
                SettleAfterPress();
            }
        }

        if (!_closed && !IsDisposed && result != WF.DragDropEffects.None &&
            _settings.Current.OverlayCloseAfterDragging && !keepOpen)
            Close();
    }

    internal DeferredDragData CreateDeferredDragData()
    {
        var data = new DeferredDragData(EnsureDragFileAsync(), _mediaFilePath is null ? _image : null);
        _dragReleased = data.Released;
        return data;
    }

    // Standalone callers own and may immediately dispose their input. The live
    // card instead lends its bitmap to CreateDeferredDragData until drag end.
    internal static WF.DataObject CreateDragData(string path, SD.Bitmap image)
    {
        var data = new WF.DataObject();
        data.SetData(WF.DataFormats.FileDrop, new[] { path });
        data.SetData(WF.DataFormats.Bitmap, CaptureService.CloneBitmap(image));
        return data;
    }

    /// <summary>
    /// A live, semi-transparent thumbnail of the capture under the cursor instead of the
    /// shell's generic file icon — the same window the editor's drag-out already uses.
    /// Losing it is cosmetic; the drag itself still has to work, so a failure is logged
    /// and the drag continues.
    /// </summary>
    internal void PrepareDragGhost()
    {
        if (_dragPrepared || _closed || IsDisposed || _dragging) return;
        try
        {
            lock (_previewSync)
            {
                if (_preview is null) return;
                _dragPreview ??= new DragPreview();
                _dragPreview.Prepare(_preview, _dpi / 96d);
                _dragPrepared = true;
            }
        }
        catch (Exception ex)
        {
            Log.Error("Could not prepare the drag thumbnail", ex);
        }
    }

    internal DragPreview? ShowDragGhost(SD.Point? mousePosition = null)
    {
        PrepareDragGhost();
        if (!_dragPrepared || _dragPreview is null) return null;
        try
        {
            _dragPreview.ShowPrepared(mousePosition);
            return _dragPreview;
        }
        catch (Exception ex)
        {
            Log.Error("Could not show the drag thumbnail", ex);
            return null;
        }
    }

    private void OnOverlayMouseUp(object? sender, WF.MouseEventArgs e)
    {
        if (e.Button != WF.MouseButtons.Left) return;
        // Still armed means the pointer never travelled far enough to start a drag.
        SettleAfterPress();
        bool clicked = _dragArmed;
        int pressedButton = _pressedButton;
        _dragArmed = false;
        SetPressed(-1);

        bool body = clicked && !_exitMotionStarted && pressedButton < 0 &&
            _cardRect.Contains(_dragStart) && _cardRect.Contains(e.Location) &&
            HitTestButton(_dragStart) < 0 && HitTestButton(e.Location) < 0;
        bool secondClick = _doublePress || e.Clicks == 2;
        bool edit = body && secondClick && _lastClickOnBody;
        _lastClickOnBody = body && !edit;
        _doublePress = false;
        if (pressedButton >= 0)
        {
            // A click is a press and release on the same button. A release after a drag,
            // or on a button the press never started on, runs nothing.
            if (clicked && !secondClick && pressedButton < _buttons.Count && _buttons[pressedButton].Bounds.Contains(e.Location))
                _buttons[pressedButton].Action();
            return;
        }
        if (edit && CanEdit) RequestEdit();
    }

    /// <summary>
    /// Asks for the editor — the Edit button, the "Annotate" menu row, the double-click and
    /// the E / Ctrl+E chord all come through here. One method for all four: raising
    /// <see cref="EditRequested"/> directly does nothing at all when nothing is listening,
    /// so the ways of asking for the same thing refused differently — one explained itself,
    /// the rest looked broken.
    /// </summary>
    private void RequestEdit()
    {
        if (EditRequested is { } edit)
        {
            edit(this);
            return;
        }
        // Nothing is listening. Error, not Info: the user just asked for the editor and is
        // being refused. The same glyph as "Copied" is what the severity glyph exists to
        // stop. Branched on the card's kind — the fall-through called every capture a
        // recording, including the screenshot card this is also reachable from.
        if (_mediaFilePath is null)
            ShowCardToast("This capture can't be edited", "The annotation editor isn't available right now.", Core.ToastSeverity.Error);
        else
            ShowCardToast("This recording can't be edited", "No video editor is available for it.", Core.ToastSeverity.Error);
    }

    private int HitTestButton(SD.Point point)
    {
        for (int i = 0; i < _buttons.Count; i++)
        {
            if (_buttons[i].Bounds.Contains(point))
                return i;
        }
        return -1;
    }

    private void SetHover(int index)
    {
        if (_hoverButton == index) return;

        _tooltipTimer.Stop();
        HideActionTooltip();
        int old = _hoverButton;
        _hoverButton = index;
        if (old >= 0 && old < _buttons.Count) Invalidate(_buttons[old].Bounds);
        if (index >= 0)
        {
            Invalidate(_buttons[index].Bounds);
            _tooltipTimer.Start();
        }
    }

    private void ShowActionTooltip()
    {
        _tooltipTimer.Stop();
        if (_closed || IsDisposed || !Visible || !_hovering || _hoverButton < 0 || _hoverButton >= _buttons.Count)
            return;

        ActionButton button = _buttons[_hoverButton];
        var tooltip = new LayeredCardTooltip(button.TooltipText, _visuals, _dpi);
        _tooltipWindow = tooltip;
        tooltip.FormClosed += (_, _) =>
        {
            if (ReferenceEquals(_tooltipWindow, tooltip))
                _tooltipWindow = null;
        };
        tooltip.ShowNear(this, RectangleToScreen(button.Bounds), RectangleToScreen(_cardRect));
    }

    private void HideActionTooltip()
    {
        _tooltipTimer.Stop();
        LayeredCardTooltip? tooltip = _tooltipWindow;
        _tooltipWindow = null;
        if (tooltip is null || tooltip.IsDisposed)
            return;

        tooltip.Close();
        tooltip.Dispose();
    }

    // The card tooltip floats over the thumbnail. Keep the alpha coverage of its
    // hairline through composition instead of cutting the corners with a region.
    internal sealed class LayeredCardTooltip : AlphaOverlayWindow
    {
        private readonly int _dpi;
        private readonly SD.Bitmap _frame;

        internal LayeredCardTooltip(string text, QuickAccessOverlayVisuals visuals, int dpi)
        {
            AccessibleName = text;
            AutoScaleMode = WF.AutoScaleMode.None;
            _dpi = Math.Clamp(dpi, 96, 480);
            _frame = Render(text, visuals, _dpi);
            ClientSize = _frame.Size;
        }

        internal static SD.Bitmap Render(string text, QuickAccessOverlayVisuals visuals, int dpi)
        {
            using var font = ThemePalette.ScaledUiFont(ThemePalette.PinnedTooltipPt, dpi / 96d);
            var layout = QuickAccessTooltipLayout.Calculate(text, font, dpi);
            var frame = PopupChrome.RenderHairline(layout.Size, layout.CornerRadius,
                visuals.TooltipBorder, visuals.TooltipFill);
            frame.SetResolution(dpi, dpi);
            using var g = SD.Graphics.FromImage(frame);

            // GDI TextRenderer clears destination alpha under the glyphs.
            g.TextRenderingHint = SD.Text.TextRenderingHint.AntiAliasGridFit;
            using var ink = new SD.SolidBrush(visuals.TooltipText);
            using var format = new SD.StringFormat(SD.StringFormat.GenericTypographic)
            {
                Alignment = SD.StringAlignment.Center,
                LineAlignment = SD.StringAlignment.Center,
                FormatFlags = SD.StringFormatFlags.NoWrap,
            };
            g.DrawString(text, font, ink, new SD.RectangleF(0, 0, frame.Width, frame.Height), format);
            return frame;
        }

        internal void ShowNear(WF.Form owner, SD.Rectangle anchor, SD.Rectangle card)
        {
            Location = QuickAccessTooltipLayout.Place(WF.Screen.FromRectangle(card).WorkingArea,
                _frame.Size, anchor, card, _dpi);
            _ = Handle;
            if (Present(_frame, Location)) Show(owner);
            else Dispose();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing) _frame.Dispose();
            base.Dispose(disposing);
        }
    }

    private Task<string> EnsureDragFileAsync()
    {
        if (_mediaFilePath is not null)
            return Task.FromResult(_mediaFilePath);
        if (_dragFileTask is { IsFaulted: true } or { IsCanceled: true })
            _dragFileTask = null;
        return _dragFileTask ??= PrepareDragFileAsync();
    }

    private Task<string> PrepareDragFileAsync()
    {
        var image = _image;
        bool edited = _imageVersion != 0;
        string? path = _historyPath;
        // No continuation on the UI thread: a target can synchronously ask for
        // the file in DragEnter before the first feedback callback.
        return Task.Run(async () =>
        {
            if (path is null && _historyPathTask is not null)
            {
                try { path = await _historyPathTask.ConfigureAwait(false); }
                catch (Exception ex) { Log.Error("History unavailable for drag", ex); }
            }
            bool hasHistory = path is not null && File.Exists(path);
            if (hasHistory && !edited) return path!;

            using var copy = CaptureService.CloneBitmap(image);
            if (hasHistory)
            {
                try
                {
                    ImageSaver.SaveFastPng(copy, path!);
                    return path!;
                }
                catch (Exception ex) { Log.Error("Failed to update the edited capture in history", ex); }
            }

            string dir = TempFileJanitor.WinShotTempDirectory;
            Directory.CreateDirectory(dir);
            string file = FileNamer.NextUniquePath(_settings, dir, "png");
            ImageSaver.SaveFastPng(copy, file);
            _ = Task.Run(() => TempFileJanitor.DeleteOldFiles(
                dir, DateTimeOffset.UtcNow, TimeSpan.FromDays(1), maxFilesToDelete: 50));
            return file;
        });
    }

    private async void CopyAsync(bool keepOpen)
        => await CopyCoreAsync(keepOpen);

    private async Task CopyCoreAsync(bool keepOpen)
    {
        using var job = App.HoldWorkerJob();
        try
        {
            if (_mediaFilePath is not null)
            {
                // Copy the recording as a real file so Outlook/Slack paste an attachment.
                var files = new System.Collections.Specialized.StringCollection { _mediaFilePath };
                WF.Clipboard.SetFileDropList(files);
            }
            else
            {
                _copyTask = CaptureService.CopyToClipboardAsync(_image);
                await _copyTask;
            }
            if (_closed || IsDisposed) return;

            _copyIcon.SetIcon(MorphIcon.Check, Visible);
            if (!keepOpen)
            {
                // No "Copied" toast: Isaiah found it ugly and asked for it gone (2026-11-03).
                // The card leaving is the confirmation; failures still raise a toast.
                Close();
                return;
            }

            ActionButton? copy = _buttons.Find(b => b.Tip.StartsWith("Copy", StringComparison.Ordinal));
            if (copy is null) return;

            copy.Label = "Copied";
            Invalidate(copy.Bounds);
            // Motion.Delay, not a hand-rolled WF.Timer: one dwell that a second copy restarts
            // and that Dispose cancels, instead of a timer that outlived the card it labelled.
            _copiedDwell?.Dispose();
            _copiedDwell = Motion.Delay(1200, () =>
            {
                _copiedDwell = null;
                if (_closed || IsDisposed) return;
                // DPI changes can rebuild the buttons during the confirmation.
                if (_buttons.Find(b => b.Tip.StartsWith("Copy", StringComparison.Ordinal)) is { } currentCopy)
                    currentCopy.Label = "Copy";
                _copyIcon.SetIcon(MorphIcon.QuickCopy, Visible);
            });
        }
        catch (Exception ex)
        {
            Log.Error("Copy to clipboard failed", ex);
            // The card used to swallow this whole: the label never became "Copied", the
            // keepOpen=false Close() above was skipped, and the clipboard still held whatever
            // it held before — with the only trace one line in the log. The status flash is
            // the card's own channel and it is directly under the pointer that just clicked.
            ReportActionFailure("Couldn't copy the capture", ex);
        }
    }

    /// <summary>
    /// Saves every open card into one folder the user picks. Each card writes through its
    /// own save path, so a recording copies its file and a screenshot encodes its bitmap,
    /// and every card closes behind its own save exactly as a single Save does.
    ///
    /// One toast at the end, not one per card: five cards raised five "Saved &lt;name&gt;"
    /// toasts that replaced each other, so the user read one filename and could not tell
    /// that a card had failed to write at all.
    /// </summary>
    private async Task SaveEveryCardAsync()
    {
        // The batch is the cards that were in the corner when the user asked, not the ones
        // that survived the folder picker. A WF.Timer ticks inside the dialog's own modal
        // loop, so with auto-close on, cards were closing (and disposing the dialog's owner)
        // while the user browsed — they dropped out of the batch and the toast reported a
        // smaller number than was asked for, with nothing saying any had been skipped.
        FastQuickActionsWindow[] cards = StackedCards();
        foreach (FastQuickActionsWindow card in cards)
            card.PauseAutoCloseTimer();

        try
        {
            string folder;
            using (var dialog = new WF.FolderBrowserDialog
            {
                Description = "Save every open capture into this folder",
                UseDescriptionForTitle = true,
                SelectedPath = _settings.Current.SaveFolder,
            })
            {
                if (dialog.ShowDialog(this) != WF.DialogResult.OK)
                {
                    foreach (FastQuickActionsWindow card in cards)
                        card.ResumeAutoCloseTimer();
                    return;
                }
                folder = dialog.SelectedPath;
            }

            await SaveCardsIntoAsync(cards, folder);
        }
        catch (Exception ex)
        {
            // This runs fire-and-forget, so without this the picker throwing meant "Save
            // all…" did nothing and said nothing.
            Log.Error("Save all failed", ex);
            ReportActionFailure("Save all didn't finish", ex);
        }
    }

    private async Task SaveCardsIntoAsync(FastQuickActionsWindow[] cards, string folder)
    {
        using var job = App.HoldWorkerJob();
        SD.Point? anchor = ToastAnchor();
        int written = 0;
        int failed = 0;
        foreach (FastQuickActionsWindow card in cards)
        {
            if (card.IsDisposed || card._closed)
                continue;
            if (await card.SaveCoreAsync(
                    askForDestination: false, closeAfterSave: true, folder: folder, announce: false))
            {
                written++;
                continue;
            }
            // A save that succeeded closed its own card. One that failed did not, and it is
            // sitting there with the countdown SaveEveryCardAsync paused for the picker —
            // so it would never auto-close again until the pointer happened to leave it.
            failed++;
            card.ResumeAutoCloseTimer();
        }

        (string title, string body) = BatchSaveConfirmation(written, failed, folder);
        // Through the file's own wrapper, not App.Toast directly: this method runs as a
        // fire-and-forget task, so a window that will not create would fault it unobserved
        // and the batch confirmation would simply never appear.
        ShowToastAt(anchor, title, body,
            failed > 0 ? Core.ToastSeverity.Error : Core.ToastSeverity.Success);
    }

    /// <summary>The batch confirmation: how many were written, where, and how many were not.</summary>
    internal static (string Title, string Body) BatchSaveConfirmation(int written, int failed, string folder)
    {
        string where = Path.GetFileName(folder.TrimEnd(Path.DirectorySeparatorChar));
        if (where.Length == 0)
            where = folder;
        // A sentence, like every other toast body on this card. A bare folder name read as a
        // fragment beside "They are still in your capture history." and the failure lines below.
        if (failed == 0)
            return (
                $"Saved {written} {(written == 1 ? "capture" : "captures")}",
                written == 1 ? $"It is in {where}." : $"All of them are in {where}.");
        if (written == 0)
            return ("Nothing was saved", $"{failed} {(failed == 1 ? "capture" : "captures")} could not be written to {where}.");
        return ($"Saved {written} of {written + failed} captures",
            $"{failed} could not be written to {where}.");
    }

    private void SaveFromInput()
        => _ = SaveCoreAsync(
            askForDestination: IsAltDown() || QuickAccessOverlayLayout.NormalizeSaveBehavior(_settings.Current.OverlaySaveButtonBehavior) == "ask",
            closeAfterSave: true);

    /// <summary>
    /// Writes this card's capture. Returns false only when the write actually failed —
    /// backing out of the dialog is not a failure — so the batch above can count what
    /// landed and what did not instead of reporting success for a partly-failed run.
    /// </summary>
    private async Task<bool> SaveCoreAsync(
        bool askForDestination, bool closeAfterSave, string? folder = null, bool announce = true)
    {
        using var job = App.HoldWorkerJob();
        try
        {
            if (_mediaFilePath is not null)
            {
                if (folder is not null)
                {
                    // Batch save: a recording is already a file, so this is a copy into
                    // the chosen folder rather than another dialog per card.
                    string copied = await CopyMediaFileIntoAsync(folder);
                    if (announce)
                        AnnounceSave(copied);
                    if (closeAfterSave && !_closed && !IsDisposed)
                        Close();
                    return true;
                }

                // The recording is already saved; Save here means "save a copy as…".
                string extension = Path.GetExtension(_mediaFilePath).TrimStart('.');
                using var mediaDialog = new WF.SaveFileDialog
                {
                    FileName = Path.GetFileName(_mediaFilePath),
                    InitialDirectory = _settings.Current.SaveFolder,
                    Filter = $"{extension.ToUpperInvariant()} file|*.{extension}|All files|*.*",
                };
                if (mediaDialog.ShowDialog(this) != WF.DialogResult.OK)
                    return true;
                string source = _mediaFilePath;
                string chosen = mediaDialog.FileName;
                await Task.Run(() => File.Copy(source, chosen, overwrite: true));
                if (announce)
                    AnnounceSave(chosen);
                if (closeAfterSave && !_closed && !IsDisposed)
                    Close();
                return true;
            }
            string destination = folder ?? _settings.Current.SaveFolder;
            Directory.CreateDirectory(destination);
            // "Automatic" reads thousands of pixels out of _image, which the background
            // thumbnail render is also reading — the same GDI+ "Object is currently in use
            // elsewhere" race every pixel edit on this card already waits out. Wait it out
            // here too, or a save landing mid-render silently falls back to PNG (or kills
            // the thumbnail). A render that never goes idle means nothing was written, so
            // this reports false and the batch above counts it as a failure, not a save.
            if (!await WaitForRenderIdleAsync()) return false;
            // Resolves against this image's own pixels before the name or the dialog's
            // preselected filter is built from it.
            string format = ImageFormatChooser.Resolve(_settings.Current.ImageFormat, _image);
            string path;
            if (askForDestination)
            {
                using var dialog = new WF.SaveFileDialog
                {
                    FileName = FileNamer.Next(_settings, format),
                    InitialDirectory = _settings.Current.SaveFolder,
                    Filter = "PNG image|*.png|JPEG image|*.jpg|WebP image|*.webp",
                    FilterIndex = format switch
                    {
                        "jpg" => 2,
                        "webp" => 3,
                        _ => 1,
                    },
                };
                if (dialog.ShowDialog(this) != WF.DialogResult.OK)
                    return true;
                path = dialog.FileName;
            }
            else
            {
                path = FileNamer.NextUniquePath(_settings, destination, format);
            }

            var copy = CaptureService.CloneBitmap(_image);
            await Task.Run(() =>
            {
                using (copy)
                    ImageSaver.Save(copy, path);
            });
            if (announce)
                AnnounceSave(path);
            if (closeAfterSave && !_closed && !IsDisposed)
                Close();
            return true;
        }
        catch (Exception ex)
        {
            // The action on the card with the highest consequence, and the only one
            // FriendlyError has exact lines for ("The drive is full.", "That folder no longer
            // exists."). The Close() above sits inside the try after the await, so a throw
            // skips it and the card stays exactly as it was — indistinguishable from a click
            // that missed, with the user believing the capture is on disk.
            //
            // Not when announce is false: that is Save all…, which counts the failures and
            // reports them once instead of stacking a toast per card.
            Log.Error("Save failed", ex);
            if (announce)
                ReportActionFailure("Couldn't save the capture", ex);
            return false;
        }
    }

    private async Task<string> CopyMediaFileIntoAsync(string folder)
    {
        string source = _mediaFilePath!;
        Directory.CreateDirectory(folder);
        // The recording's own name, the way the single-card Save dialog seeds it. Running
        // it through the filename template instead meant the same recording landed on disk
        // under two different names depending on which of the two saves the user used.
        string destination = Path.Combine(folder, Path.GetFileName(source));
        if (File.Exists(destination))
            destination = FileNamer.NextUniquePath(_settings, folder, Path.GetExtension(source).TrimStart('.'));
        await Task.Run(() => File.Copy(source, destination, overwrite: false));
        return destination;
    }

    /// <summary>
    /// Says where the file went. Saving from the card closes it, so without this the whole
    /// interaction was a card flying off screen and nothing else — no filename, no folder,
    /// no confirmation that anything was written at all.
    /// </summary>
    private void AnnounceSave(string path)
    {
        (string title, string body) = SaveConfirmation(path);
        ShowCardToast(title, body, Core.ToastSeverity.Success);
    }

    /// <summary>
    /// The save confirmation as the toast phrases it. A sentence naming the folder, the
    /// same shape <see cref="BatchSaveConfirmation"/> settled on: a bare filename fragment
    /// answered "did it save?" but not "where did it go?", which is the question the card
    /// flying off screen actually leaves you with.
    /// </summary>
    internal static (string Title, string Body) SaveConfirmation(string path)
    {
        string folder = Path.GetFileName(Path.GetDirectoryName(path)?.TrimEnd(Path.DirectorySeparatorChar) ?? string.Empty);
        string name = Path.GetFileName(path);
        return folder.Length == 0
            ? ("Saved", $"{name} is on disk.")
            : ("Saved", $"{name} is in {folder}.");
    }

    private void OpenMediaFile()
    {
        try
        {
            Process.Start(new ProcessStartInfo(_mediaFilePath!) { UseShellExecute = true });
            Close();
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to open {_mediaFilePath}", ex);
            ReportActionFailure("Couldn't open the capture", ex);
        }
    }

    private static bool IsAltDown() => (WF.Control.ModifierKeys & WF.Keys.Alt) == WF.Keys.Alt;

    private const int WhKeyboardLl = 13;
    private const int WmKeyDown = 0x0100;
    private const int WmSysKeyDown = 0x0104;
    private const int VkShift = 0x10;
    private const int VkControl = 0x11;
    private const int VkMenu = 0x12;

    private delegate IntPtr HookProc(int code, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyboardHookStruct
    {
        public uint VirtualKey;
        public uint ScanCode;
        public uint Flags;
        public uint Time;
        public IntPtr ExtraInfo;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetWindowsHookExW(int idHook, HookProc callback, IntPtr module, uint threadId);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnhookWindowsHookEx(IntPtr hook);

    [DllImport("user32.dll")]
    private static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr wParam, IntPtr lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetModuleHandleW(string? name);

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int vKey);

    [DllImport("user32.dll")]
    private static extern int GetDpiForWindow(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int x,
        int y,
        int width,
        int height,
        uint flags);

    [DllImport("winmm.dll", EntryPoint = "timeBeginPeriod")]
    private static extern uint TimeBeginPeriod(uint period);

    [DllImport("winmm.dll", EntryPoint = "timeEndPeriod")]
    private static extern uint TimeEndPeriod(uint period);

    private enum ActionButtonShape
    {
        Circle,
        Pill,
    }

    private sealed class ActionButton(
        string tip,
        string accessibleName,
        string tooltipText,
        SD.Rectangle bounds,
        Action action,
        ActionButtonShape shape,
        int cornerRadius,
        SD.Bitmap? icon)
        : IDisposable
    {
        public string Tip { get; } = tip;
        public string AccessibleName { get; } = accessibleName;
        public string TooltipText { get; } = tooltipText;
        public SD.Rectangle Bounds { get; } = bounds;
        public Action Action { get; } = action;
        public ActionButtonShape Shape { get; } = shape;
        public int CornerRadius { get; } = cornerRadius;
        public string? Label { get; set; }
        public SD.Font? LabelFont { get; init; }
        public SD.Bitmap? Icon { get; } = icon;
        public SD.Bitmap? Border { get; set; }

        public void Dispose()
        {
            LabelFont?.Dispose();
            Border?.Dispose();
            // Icon is NOT disposed: glyphs are shared out of the process-wide IconCache.
        }
    }

    private sealed class OverlayAccessibleObject(FastQuickActionsWindow owner)
        : WF.Control.ControlAccessibleObject(owner)
    {
        public override int GetChildCount() => owner._buttons.Count;

        public override WF.AccessibleObject? GetChild(int index) =>
            index >= 0 && index < owner._buttons.Count
                ? new ActionAccessibleObject(owner, index)
                : null;

        public override WF.AccessibleObject? GetFocused() =>
            owner._focusedButton >= 0 ? GetChild(owner._focusedButton) : base.GetFocused();
    }

    private sealed class ActionAccessibleObject(FastQuickActionsWindow owner, int index) : WF.AccessibleObject
    {
        private ActionButton Button => owner._buttons[index];

        public override string? Name
        {
            get => Button.AccessibleName;
            set { }
        }

        public override string? Help => Button.Tip;
        public override string? DefaultAction => "Press";
        public override WF.AccessibleRole Role => WF.AccessibleRole.PushButton;
        public override WF.AccessibleStates State =>
            WF.AccessibleStates.Focusable |
            (owner._focusedButton == index ? WF.AccessibleStates.Focused : WF.AccessibleStates.None);
        public override SD.Rectangle Bounds => owner.RectangleToScreen(Button.Bounds);
        public override WF.AccessibleObject? Parent => owner.AccessibilityObject;

        public override void DoDefaultAction()
        {
            if (owner.IsDisposed)
                return;
            if (owner.InvokeRequired)
                owner.BeginInvoke(Button.Action);
            else
                Button.Action();
        }
    }
}
