using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Editor.Background;
using WinShot.History;
using WinShot.Ocr;
using WinShot.Overlay;
using WinShot.Pin;
using WinShot.Recording;
using WinShot.Scrolling;
using WinShot.SettingsUi;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot;

public partial class App : Application
{
    private const int OverlayDismissDelayMs = 80;
    private const int AutoCopyFailureCooldownMs = 8_000;

    private WF.NotifyIcon? _tray;
    private HotkeyManager? _hotkeys;
    private readonly SettingsService _settings;
    private readonly Program? _startup;

    public App() => _settings = new();

    internal App(Program startup)
    {
        _startup = startup;
        _settings = startup.Settings;
        _tray = startup.Tray;
        _hotkeys = startup.Hotkeys;
    }

    private HistoryService _history = null!;
    private RecordingController? _recording;
    private RecordingRecoveryStartup? _recordingRecovery;
    private bool _captureInProgress;
    private ScreenColorResultsWindow? _screenColorResults;
    private LiveScreenColorPicker? _liveColorPicker;
    private readonly ScreenColorHistory _screenColorHistory = new();
    private string? _pendingCaptureCommand;
    private PostCaptureSet? _queuedThen;
    private HostFrame? _incomingFrame, _queuedFrame, _activeFrame;
    private Action? _cancelSelector;
    /// <summary>Process that owned the foreground window when the current capture was asked
    /// for. Stamped into the history file name so the tile can show a source-app badge.</summary>
    private string? _captureSourceApp;

    /// <summary>
    /// The <c>?then=</c> set from the URL that started the capture now running, consumed by
    /// the first <see cref="HandleCapture"/> that follows. A single slot is safe because a
    /// single capture is: <see cref="QueueCaptureCommand"/> and <see cref="RunCaptureFlow"/>
    /// both drop anything that arrives while <see cref="_captureInProgress"/> is set.
    /// </summary>
    private PostCaptureSet? _pendingThenOverride;
    private bool _pendingCaptureDrainActive;

    /// <summary>One-shot, run when the current capture flow ends: the History window that hid
    /// itself for the shot puts itself back.</summary>
    private Action? _afterCaptureFlow;
    private long _autoCopySuppressedUntilTick;
    internal DirectEditCaptureTestHooks? DirectEditTestHooks { get; set; }
    internal SettingsService SettingsForTest => _settings;

    private bool _tooltipsInstalled;
    private WF.ToolStripMenuItem? _recentColorsMenuItem;
    private WF.ToolStripMenuItem? _recordingStatusMenuItem;
    private WF.ToolStripMenuItem? _stopRecordingMenuItem;
    private WF.ToolStripMenuItem? _updateMenuItem;
    private UpdateCheckResult? _pendingUpdate;
    private bool _updateInProgress;

    /// <summary>
    /// Survey's shared tooltip shows on mouseenter with ZERO delay; the module exists
    /// specifically to kill the ~1.5s native chip, because "a control that only answers
    /// 'what is this?' after a delay reads as having no tooltip at all"
    /// (components/Tooltip.jsx:22-31, 144-162). WPF's 1000ms default is the same
    /// anti-pattern, so drop it app-wide, and centre the chip under its target the way
    /// tooltipAnchorFor('below') does (Tooltip.jsx:73-98) — WPF's Bottom placement is
    /// left-aligned. ShowDuration is left alone: .NET 8 already defaults to no auto-dismiss.
    /// </summary>
    internal void InstallInstantTooltips()
    {
        if (_tooltipsInstalled) return;
        _tooltipsInstalled = true;
        ToolTipService.InitialShowDelayProperty.OverrideMetadata(
            typeof(FrameworkElement), new FrameworkPropertyMetadata(0));
        ToolTipService.BetweenShowDelayProperty.OverrideMetadata(
            typeof(FrameworkElement), new FrameworkPropertyMetadata(0));
        EventManager.RegisterClassHandler(typeof(ToolTip), ToolTip.OpenedEvent,
            new RoutedEventHandler(static (sender, _) =>
            {
                if (sender is not ToolTip tip || tip.Placement != PlacementMode.Bottom) return;
                if (tip.PlacementTarget is not FrameworkElement target) return;
                tip.HorizontalOffset = (target.ActualWidth - tip.ActualWidth) / 2;
            }));
    }

    protected override void OnStartup(StartupEventArgs e)
    {
        var startup = Stopwatch.StartNew();
        base.OnStartup(e);

        string[] incoming = (_startup?.IsWorker == true
            ? CommandServer.WorkerArguments(e.Args) : CommandServer.ParseArguments(e.Args)).ToArray();

        if (_startup is null)
        {
            ThemedMessageDialog.Show(null, "WinShot is already running", "Look for it in the system tray.");
            Shutdown();
            return;
        }

        DispatcherUnhandledException += (_, args) =>
        {
            Log.Error("Unhandled UI exception", args.Exception);
            ShowBalloon("WinShot error", FriendlyError.For(args.Exception), ToastSeverity.Error);
            args.Handled = true;
        };
        AppDomain.CurrentDomain.UnhandledException += (_, args) =>
            Log.Error("Unhandled exception", args.ExceptionObject as Exception);

        _history = _startup.Isolated
            ? new HistoryService(_settings, () => Path.Combine(SettingsService.Dir, "History"))
            : new HistoryService(_settings);
        if (_startup.IsWorker)
        {
            _workerSettingsStamp = SettingsStamp();
            if (!_startup.Isolated)
            {
                Core.FocusAssist.RecoverFromCrash();
                _ = Task.Run(() =>
                {
                    ProtocolRegistrar.EnsureRegistered();
                    ProtocolRegistrar.EnsureOpenWithRegistered();
                });
                Dispatcher.BeginInvoke(() => RunRecordingRecoveryAtStartup(startupCommandActive: false),
                    System.Windows.Threading.DispatcherPriority.ApplicationIdle);
            }
            _startup.Attach(this);
            StartWorkerIdleTimer(_startup);
            foreach (string raw in incoming) RunWorkerCommand(raw);
            return;
        }

        _settings.Changed += RegisterHotkeys;
        SetupTray();
        HandleRegistrationFailures(_startup.FailedHotkeys);

        // Recovery must never race a new recording writing its own breadcrumb.
        if (!_startup.Isolated) Core.FocusAssist.RecoverFromCrash();
        _startup.Attach(this);
        Dispatcher.BeginInvoke(EnsureCommandHooks, System.Windows.Threading.DispatcherPriority.ApplicationIdle);

        bool launchAtStartup = _settings.Current.LaunchAtStartup;
        if (!_startup.Isolated) _ = Task.Run(() =>
        {
            ProtocolRegistrar.EnsureRegistered();
            ProtocolRegistrar.EnsureOpenWithRegistered();
            StartupRegistration.Reconcile(launchAtStartup);
        });
        _ = Task.Run(() => CaptureSound.Warm(_settings.Current));
        if (!_startup.Isolated)
            Dispatcher.BeginInvoke(AnnounceCompletedUpdate, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
        Dispatcher.BeginInvoke(PrepareCaptureTools, System.Windows.Threading.DispatcherPriority.ApplicationIdle);

        // After the tray icon exists (it is what the bubble points at) and after any startup
        // command has had its turn, so onboarding never lands on top of a capture.
        if (!_settings.Current.HasCompletedFirstRun && incoming.Length == 0)
        {
            Dispatcher.BeginInvoke(ShowFirstRunWelcome, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
        }

        if (!_startup.Isolated && !UpdateService.IsStoreManaged && _settings.Current.CheckForUpdatesOnStartup)
            _ = Task.Run(StartupUpdateCheckAsync);

        Log.Info("WinShot started");
        Log.Info($"Perf startup: main-to-ready={_startup.ReadyMs} OnStartup={startup.ElapsedMilliseconds} ms");

        foreach (string raw in incoming)
            if (CommandServer.ParseCommand(raw) is string command)
                RunCommand(command, CommandServer.ParseOptions(raw));

        // Recovery stays behind normal startup initialization and never interrupts an
        // activation that immediately opens a capture/recording/settings surface.
        if (!_startup.Isolated) Dispatcher.BeginInvoke(
            () => RunRecordingRecoveryAtStartup(startupCommandActive: incoming.Length != 0),
            System.Windows.Threading.DispatcherPriority.ApplicationIdle);
    }

    private long _workerIdleSince;
    private int _workerJobs;
    private DateTime _workerSettingsStamp;

    private static DateTime SettingsStamp() =>
        File.GetLastWriteTimeUtc(Path.Combine(SettingsService.Dir, "settings.json"));

    private void StartWorkerIdleTimer(Program worker)
    {
        int grace = int.TryParse(Environment.GetEnvironmentVariable("WINSHOT_WORKER_IDLE_MS"), out int ms)
            && ms > 0 ? ms : 18_000;
        var timer = new System.Windows.Threading.DispatcherTimer(
            System.Windows.Threading.DispatcherPriority.Background, Dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(Math.Clamp(grace / 5, 50, 500)),
        };
        timer.Tick += (_, _) =>
        {
            if (CaptureBusyForCleanup || _pendingCaptureDrainActive || _pendingCaptureCommand != null ||
                _updateInProgress ||
                Volatile.Read(ref _workerJobs) != 0 || FastPinWindow.AnyOpen ||
                Windows.Cast<Window>().Any(w => w.IsVisible) ||
                HasWorkerWindow())
            {
                _workerIdleSince = 0;
                return;
            }
            long now = Environment.TickCount64;
            if (_workerIdleSince == 0) _workerIdleSince = now;
            if (now - _workerIdleSince < grace) return;
            if (!worker.TryRetireWorker()) return;
            timer.Stop();
            if (worker.Isolated && Environment.GetEnvironmentVariable("WINSHOT_WORKER_RETIRING_EVENT") is { } name &&
                EventWaitHandle.TryOpenExisting(name, out var retiring))
            {
                using (retiring) retiring.Set();
                if (EventWaitHandle.TryOpenExisting(name + ".Continue", out var resume))
                    using (resume) resume.WaitOne(5000);
            }
            Shutdown();
        };
        timer.Start();
    }

    // EnumThreadWindows also returns false when the thread has no windows.
    // Only the callback's observation proves a native popup is still showing.
    internal static bool HasWorkerWindow()
    {
        var helpers = new HashSet<nint>();
        foreach (WF.Form form in WF.Application.OpenForms)
        {
            if (!form.IsHandleCreated) continue;
            if (SelectorSurfaces.IsParked(form) || form is FastQuickActionsWindow { IsStandbyOrParked: true } ||
                form is AlphaOverlayWindow or QuickAccessTooltipWindow or ToastWindow ||
                form is LayeredCardForm { HasCaptureSurface: false } || form.Opacity == 0)
                helpers.Add(form.Handle);
            else if (form.Visible)
                return true;
        }
        bool visible = false;
        EnumThreadWindows(GetCurrentThreadId(), (hwnd, _) =>
        {
            visible = !helpers.Contains(hwnd) && IsWindowVisible(hwnd);
            return !visible;
        }, 0);
        return visible;
    }

    private delegate bool WindowCallback(nint hwnd, nint data);
    [DllImport("user32.dll")]
    private static extern bool EnumThreadWindows(uint thread, WindowCallback callback, nint data);
    [DllImport("kernel32.dll")]
    private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(nint hwnd);

    internal void RunWorkerCommand(string raw, HostFrame? frame = null)
    {
        _incomingFrame = frame;
        try { RouteWorkerCommand(raw); }
        finally { _incomingFrame?.Dispose(); _incomingFrame = null; }
    }

    private void RouteWorkerCommand(string raw)
    {
        _workerIdleSince = 0;
        if (raw == "welcome") { ShowFirstRunWelcome(); return; }
        if (raw == "tray-double-click") { TrayDoubleClick(); return; }
        if (raw == "--quit") { Shutdown(); return; }
        if (raw.StartsWith("hotkey:", StringComparison.Ordinal))
        {
            if (!HotkeyInputCapture.IsActive) DispatchHotkey(raw[7..]);
            if (_startup?.Isolated == true && Environment.GetEnvironmentVariable("WINSHOT_HANDLED_EVENT") is string name &&
                name.Length != 0)
            {
                if (Semaphore.TryOpenExisting(name, out var counter))
                    using (counter) counter.Release();
                else if (EventWaitHandle.TryOpenExisting(name, out var handled))
                    using (handled) handled.Set();
            }
            return;
        }
        if (CommandServer.ParseCommand(raw) is string command)
            RunCommand(command, CommandServer.ParseOptions(raw));
    }

    private T TrackWorkerJob<T>(T job) where T : Task
    {
        if (_startup?.IsWorker == true)
        {
            Interlocked.Increment(ref _workerJobs);
            _ = job.ContinueWith(_ => Interlocked.Decrement(ref _workerJobs),
                CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        }
        return job;
    }

    internal static IDisposable? HoldWorkerJob() => Current is App { _startup.IsWorker: true } app
        ? new WorkerJob(app) : null;

    private sealed class WorkerJob : IDisposable
    {
        private readonly App _app;

        internal WorkerJob(App app)
        {
            _app = app;
            Interlocked.Increment(ref app._workerJobs);
        }

        public void Dispose() => Interlocked.Decrement(ref _app._workerJobs);
    }

    private bool _commandHooksReady;

    private void EnsureCommandHooks()
    {
        if (_commandHooksReady) return;
        // Every pin in the app gets a pencil chip, including the ones App does not build
        // itself (the recording completion card raises its own), so the editor handoff is
        // registered once here rather than at each construction site.
        FastPinWindow.DefaultEditHandler = image => OpenEditorFromPin(image, null);
        FastPinWindow.DefaultEditHandlerAt = (image, where) => OpenEditorFromPin(image, where);
        // The recognizer is cached per language, so pushing the choice here is enough:
        // the next capture rebuilds the engine, and a settings save never pays for it.
        _settings.Changed += () => OcrService.PreferredLanguage = _settings.Current.OcrLanguage;

        OcrService.PreferredLanguage = _settings.Current.OcrLanguage;
        Editor.EditorWindow.RegionCaptureProvider = CaptureRegionForEditorAsync;
        _commandHooksReady = true;
    }

    private void PrepareCaptureTools()
    {
        // The tray and startup command are ready before this timer even starts.
        // Yield to input and try again if a selector or recorder is active.
        var editorIdle = new System.Windows.Threading.DispatcherTimer(
            System.Windows.Threading.DispatcherPriority.ApplicationIdle, Dispatcher)
        {
            Interval = TimeSpan.FromSeconds(3),
        };
        editorIdle.Tick += (_, _) =>
        {
            if (CaptureBusyForCleanup) return;
            editorIdle.Stop();
            if (Dispatcher.HasShutdownStarted) return;
            try { EditorWindow.Prewarm(_settings, _history); }
            catch (Exception ex) { Log.Error("Editor prewarm failed (non-fatal)", ex); }
        };
        editorIdle.Start();

        KeepFreezeSourceWarm();
        MsaaElementDetector.HoldScreenReaderMutex();
        // Yield to input between tools. A command-line capture can already own a
        // selector when idle runs, so don't rent a second set of monitor panes.
        Dispatcher.BeginInvoke(() =>
        {
            if (_captureInProgress || _recording?.BlocksStartupRecovery == true) return;
            try
            {
                var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
                try { selector.Prewarm(); }
                finally { FastRegionSelectorDialog.Return(selector); }
            }
            catch (Exception ex) { Log.Error("Selector prewarm failed (non-fatal)", ex); }
        }, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
        Dispatcher.BeginInvoke(() =>
        {
            if (_captureInProgress || _recording?.BlocksStartupRecovery == true) return;
            try { FastQuickActionsWindow.Warm(_settings); }
            catch (Exception ex) { Log.Error("Quick Access prewarm failed (non-fatal)", ex); }
        }, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
        Dispatcher.BeginInvoke(() =>
        {
            if (_captureInProgress) return;
            try
            {
                _liveColorPicker ??= new LiveScreenColorPicker();
                _liveColorPicker.Prepare();
                ColorResultsWindow(MonitorPlacement.Active()).Prepare();
            }
            catch (Exception ex) { Log.Error("Color picker prewarm failed (non-fatal)", ex); }
        }, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
    }

    private void RunRecordingRecoveryAtStartup(bool startupCommandActive)
    {
        _recordingRecovery ??= new RecordingRecoveryStartup(
            excludedPaths => RecordingTempRecovery.Discover(excludedPaths: excludedPaths),
            candidate => RecordingTempRecovery.Recover(
                candidate.Path,
                _settings.Current.SaveFolder,
                FileNamer.Next(_settings, candidate.Extension)),
            recoveredPath => _history.AddFile(recoveredPath));

        HistoryService history = _history;

        bool recordingActive = startupCommandActive ||
            _captureInProgress ||
            (_recording?.BlocksStartupRecovery ?? false);
        string? activeTempPath = _recording?.ActiveTempPath;

        RecordingRecoveryRunResult result;
        try
        {
            result = _recordingRecovery.Run(
                settingsReady: true,
                historyReady: true,
                recordingActive,
                activeTempPath,
                candidates =>
                {
                    ThemeResources.EnsureLoaded();
                    var dialog = new RecordingRecoveryWindow(candidates);
                    return dialog.ShowDialog() == true
                        ? RecordingRecoveryDecision.Recover
                        : RecordingRecoveryDecision.KeepForLater;
                });
        }
        catch (Exception ex)
        {
            Log.Error("Recording startup recovery check failed; temp files were not changed", ex);
            ShowBalloon("Recording recovery", "Couldn't check unfinished recordings. Temp files were not changed.", ToastSeverity.Error);
            return;
        }

        foreach (string warning in result.HistoryWarnings)
            Log.Error($"Recovered recording was not added to History: {warning}");

        if (result.RecoveredPaths.Count > 0)
        {
            string latest = result.RecoveredPaths[^1];
            try
            {
                Action<string>? onEdit = Path.GetExtension(latest).Equals(".mp4", StringComparison.OrdinalIgnoreCase)
                    ? path =>
                    {
                        ThemeResources.EnsureLoaded();
                        var editor = new VideoEditorWindow(path, _settings, history);
                        TrackFirstRender(editor, "video editor window");
                        editor.Show();
                    }
                    : null;
                RecordingCompletionOverlay.Show(latest, _settings, onEdit);
            }
            catch (Exception ex)
            {
                Log.Error("Failed to show recording recovery toast", ex);
                ShowBalloon("Recording recovered", Path.GetFileName(latest), ToastSeverity.Success);
            }

            if (result.RecoveredPaths.Count > 1)
                ShowBalloon("Recordings recovered", $"Recovered {result.RecoveredPaths.Count} recordings.", ToastSeverity.Success);
        }

        foreach (RecordingRecoveryFailure failure in result.Failures)
        {
            Log.Error($"Failed to recover recording; source retained at {failure.TempPath}", failure.Error);
            ThemedMessageDialog.Show(null, "Recovery failed",
                $"{failure.TempPath}\n\n" +
                "The original file is still safe at that location. Check the save folder and available space, then try again next time.\n\n" +
                FriendlyError.For(failure.Error));
        }
    }

    /// <summary>
    /// The selector opens already frozen only when the Desktop Duplication device is warm.
    /// It no longer ages out, but Windows still takes it away: a display change, the lock
    /// screen or a UAC prompt, and sleep all lose the duplication, and the next capture then
    /// paid the cold open. Each of those re-arms it a moment after Windows settles.
    /// </summary>
    private void KeepFreezeSourceWarm()
    {
        try
        {
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged += OnFreezeSourceLost;
            Microsoft.Win32.SystemEvents.SessionSwitch += OnSessionSwitch;
            Microsoft.Win32.SystemEvents.PowerModeChanged += OnPowerModeChanged;
        }
        catch (Exception ex)
        {
            Log.Error("Could not watch for display and session changes (non-fatal)", ex);
        }
    }

    private void StopKeepingFreezeSourceWarm()
    {
        try
        {
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged -= OnFreezeSourceLost;
            Microsoft.Win32.SystemEvents.SessionSwitch -= OnSessionSwitch;
            Microsoft.Win32.SystemEvents.PowerModeChanged -= OnPowerModeChanged;
        }
        catch
        {
            // Exiting anyway.
        }
    }

    private void OnFreezeSourceLost(object? sender, EventArgs e) => RewarmFreezeSourceSoon();

    private void OnSessionSwitch(object? sender, Microsoft.Win32.SessionSwitchEventArgs e)
    {
        if (e.Reason is Microsoft.Win32.SessionSwitchReason.SessionUnlock
            or Microsoft.Win32.SessionSwitchReason.ConsoleConnect
            or Microsoft.Win32.SessionSwitchReason.RemoteConnect)
            RewarmFreezeSourceSoon();
    }

    private void OnPowerModeChanged(object? sender, Microsoft.Win32.PowerModeChangedEventArgs e)
    {
        if (e.Mode == Microsoft.Win32.PowerModes.Resume)
            RewarmFreezeSourceSoon();
    }

    private int _rewarmPending;

    /// <summary>Re-arms the freeze source after Windows has had a couple of seconds to
    /// finish the change (monitors re-enumerate, the desktop comes back). Collapses a burst
    /// of events into one, and never runs while a recording holds the outputs.</summary>
    private void RewarmFreezeSourceSoon()
    {
        if (Interlocked.Exchange(ref _rewarmPending, 1) == 1)
            return;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(2000).ConfigureAwait(false);
                Interlocked.Exchange(ref _rewarmPending, 0);
                if (_recording is { IsRecording: true })
                    return;
                CaptureService.RebuildFreezeSource();
            }
            catch (Exception ex)
            {
                Interlocked.Exchange(ref _rewarmPending, 0);
                Log.Error("Re-warming the freeze source failed (non-fatal)", ex);
            }
        });
    }

    protected override void OnExit(ExitEventArgs e)
    {
        if (_startup?.IsWorker != true) StopKeepingFreezeSourceWarm();
        // Persist in-memory settings (e.g. FileNamer's counter) without re-triggering hotkey registration.
        _settings.Changed -= RegisterHotkeys;
        // A second instance shuts down before Load() ever runs — nothing to persist there.
        // An external save can already have changed the host's hotkeys while a
        // worker is warm. Never roll those changes back with our stale copy.
        if (_settings.IsLoaded && (_startup?.IsWorker != true || SettingsStamp() == _workerSettingsStamp))
            try { _settings.Save(); } catch (Exception ex) { Log.Error("Failed to persist settings on exit", ex); }

        try { _recording?.Shutdown(); } catch (Exception ex) { Log.Error("Failed to stop recording on exit", ex); }
        if (_startup?.IsWorker == true)
        {
            FastRegionSelectorDialog.DisposeParked();
            FastAllInOneSelectorDialog.DisposeParked();
            FastQuickActionsWindow.DisposeStandby();
        }
        _tray?.ContextMenuStrip?.Dispose();
        _liveColorPicker?.Dispose();
        _screenColorResults?.Dispose();
        try { CaptureService.ReleaseCaptureResources(); } catch (Exception ex) { Log.Error("Failed to release capture resources on exit", ex); }
        base.OnExit(e);
    }

    private void SetupTray()
    {
        if (_tray is null) return;
        // WinForms asks for the strip on button-up. Build it on button-down
        // or at idle, whichever happens first, so input can run ahead of it.
        _tray.MouseDown += (_, args) =>
        {
            if (args.Button == WF.MouseButtons.Right) EnsureTrayMenu();
        };
        Dispatcher.BeginInvoke(EnsureTrayMenu, System.Windows.Threading.DispatcherPriority.ApplicationIdle);
        // While a take is running the icon IS a stop square, so double-clicking it has to stop
        // the recording. It used to launch a region screenshot over the live take instead.
        _tray.DoubleClick += (_, _) => TrayDoubleClick();
        _tray.BalloonTipClicked += (_, _) => { if (_pendingUpdate is not null) _ = InstallPendingUpdateAsync(); };
        _settings.Changed += ApplyTrayVisibility;
    }

    private void TrayDoubleClick()
    {
        EnsureCommandHooks();
        if (_recording is { IsRecording: true } recording)
            recording.RequestStop();
        else
            QueueCaptureCommand("capture-area");
    }

    internal void EnsureTrayMenu()
    {
        if (_tray is null || _tray.ContextMenuStrip is not null) return;
        // Build the rows on first open, including any update found in the meantime.
        var menu = new WF.ContextMenuStrip();
        menu.Opening += (_, args) =>
        {
            EnsureCommandHooks();
            if (_recentsMenuItem is not null) return;
            TrayMenuParts parts = PopulateTrayMenu(menu, _settings.Current, TrayAction);
            _desktopIconsMenuItem = parts.DesktopIcons;
            _recentsMenuItem = parts.Recents;
            _recentColorsMenuItem = parts.RecentColors;
            _updateMenuItem = parts.Update;
            if (_pendingUpdate is not null) ShowUpdateMenuItem(_pendingUpdate);
            args.Cancel = false; // WinForms pre-cancels opening an empty strip.
        };
        // Filled when the tray menu opens, not when the submenu does: a row with no items has
        // no arrow and never opens, so waiting for DropDownOpening left it empty for good.
        menu.Opening += (_, _) => PopulateRecentCaptures();
        menu.Opening += (_, _) => PopulateRecentColors();
        menu.Opening += (_, _) => RefreshTrayRecordingRows(menu);
        // The desktop-icon row's checked state is only true while WinShot is holding them
        // hidden, and a capture guard can change that behind the menu's back.
        menu.Opening += (_, _) => RefreshDesktopIconsMenuItem();
        // Start decoding the Recent captures thumbnails while the pointer is still on its
        // way down the menu, so the submenu usually opens with them already there.
        menu.Opening += (_, _) => WarmRecentThumbnails();
        // Re-rasterized on every open, not once: the tray menu follows the pointer, and a
        // 100 % raster opening on the 150 % monitor is the whole defect.
        menu.Opening += (_, _) => ScaleMenuGlyphs(menu);
        _tray.ContextMenuStrip = menu;
    }

    private IDisposable? _trayConfirmation;

    /// <summary>
    /// A short confirmation beat on the tray mark for the two silent successes — a copy and
    /// a save. Both currently finish with a toast that can be missed and nothing else; the
    /// icon is the one thing already on screen and already looked at.
    /// </summary>
    private void PlayTrayConfirmation()
    {
        if (_tray is null || !_tray.Visible)
            return;

        _trayConfirmation?.Dispose();
        _trayConfirmation = Motion.Run(
            TrayConfirmationMs,
            // Linear, because the callback below is a three-phase TIMELINE and needs the
            // clock, not a shape. EaseOutBack driving it directly put the eased value above
            // 1.0 from t=0.36 to t=0.85, which the clamp then flattened: the badge collapsed
            // at a third of the way in and the rest of the tween drew nothing while still
            // holding the high-resolution timer.
            static p => p,
            progress =>
            {
                double scale = TrayIconFactory.ConfirmationBadgeScale(progress);
                if (_tray is null)
                    return;
                // TrayIconFactory quantizes the badge to seven cached steps, so ~78 frames
                // produce at most 7 icons. Assigning every frame anyway cost a
                // Shell_NotifyIcon round-trip per frame for no visible difference.
                SD.Icon icon = TrayIconFactory.Create(TrayIconVariant.Confirm, scale);
                if (!ReferenceEquals(_tray.Icon, icon))
                    _tray.Icon = icon;
            },
            () =>
            {
                _trayConfirmation = null;
                RefreshDesktopIconsMenuItem(); // restores Normal, or Slashed if that is the state
            });
    }

    private const int TrayConfirmationMs = TrayIconFactory.ConfirmationMs;

    private WF.ToolStripMenuItem? _desktopIconsMenuItem;
    private WF.ToolStripMenuItem? _recentsMenuItem;
    private bool _desktopIconsHiddenByTray;

    private void ApplyTrayVisibility()
    {
        if (_tray is null) return;
        bool wanted = _settings.Current.ShowTrayIcon;
        if (_tray.Visible != wanted)
            _tray.Visible = wanted;
    }

    /// <summary>The manual toggle over the same DesktopIcons the capture guard uses. The
    /// tray mark picks up a slash while WinShot is the one holding them hidden, because a
    /// hidden desktop with no visible cause is a support call.</summary>
    private void ToggleDesktopIcons()
    {
        try
        {
            if (DesktopIcons.Visible)
            {
                DesktopIcons.Hide();
                _desktopIconsHiddenByTray = true;
            }
            else
            {
                DesktopIcons.Show();
                _desktopIconsHiddenByTray = false;
            }
        }
        catch (Exception ex)
        {
            Log.Error("Toggling desktop icons failed", ex);
            ShowBalloon("Desktop icons", "Windows would not let WinShot change the desktop right now.", ToastSeverity.Error);
        }
        RefreshDesktopIconsMenuItem();
    }

    private void RefreshDesktopIconsMenuItem()
    {
        if (_desktopIconsMenuItem is null) return;
        bool hidden = !DesktopIcons.Visible;
        _desktopIconsMenuItem.Checked = hidden;
        _desktopIconsMenuItem.Text = hidden ? "Show desktop icons" : "Hide desktop icons";
        if (!hidden)
            _desktopIconsHiddenByTray = false;
        if (_tray is not null)
        {
            _tray.Icon = _desktopIconsHiddenByTray
                ? TrayIconFactory.Create(TrayIconVariant.Slashed)
                : TrayIconFactory.Create();
        }
    }

    /// <summary>The last few captures, with their own thumbnails in the icon gutter that is
    /// now there anyway.</summary>
    /// <remarks>
    /// The submenu opens at once and the thumbnails fill in. It used to decode six
    /// full-size captures on the UI thread every time the pointer crossed "Recent captures",
    /// which froze the whole tray menu for the better part of a second on 4K shots. They are
    /// now decoded off-thread (started as soon as the tray menu itself opens, so they are
    /// usually ready by the time the submenu is reached) and kept until the file changes.
    /// </remarks>
    private void PopulateRecentCaptures()
    {
        if (_recentsMenuItem is null) return;
        // The images belong to the thumbnail cache, not to the rows.
        _recentsMenuItem.DropDownItems.Clear();

        List<string> recent = ReadRecentCaptures();
        if (recent.Count == 0)
        {
            _recentsMenuItem.DropDownItems.Add(new WF.ToolStripMenuItem("No captures yet") { Enabled = false });
            return;
        }

        int size = MenuGlyphPixels(_recentsMenuItem.Owner?.DeviceDpi ?? 96);
        foreach (string path in recent)
        {
            string file = path;
            var item = new WF.ToolStripMenuItem(Path.GetFileName(file))
            {
                // Same gutter as the Segoe glyphs above it, so it has to be the same size at
                // the same DPI — a fixed 16 px thumbnail sits small in a 24 px gutter at 150%.
                Image = CachedRecentThumbnail(file, size),
                Tag = new RecentCaptureRow(file),
            };
            item.Click += (_, _) => EditFromHistory(file);
            _recentsMenuItem.DropDownItems.Add(item);
        }
        WarmRecentThumbnails(recent, size);
    }

    /// <summary>Marks a recent-capture row, so a late thumbnail finds its row. A tag of its
    /// own type keeps ScaleMenuGlyphs (which reads string tags as glyphs) away from it.</summary>
    private sealed record RecentCaptureRow(string Path);

    private List<string> ReadRecentCaptures()
    {
        try
        {
            return _history.GetItems().Take(RecentCaptureCount).ToList();
        }
        catch (Exception ex)
        {
            Log.Error("Reading recent captures for the tray menu failed", ex);
            return [];
        }
    }

    private const int RecentCaptureCount = 6;

    private readonly Dictionary<(string Path, int Size), (DateTime Stamp, SD.Image Image)> _recentThumbnails = new();
    private bool _recentThumbnailsLoading;

    private SD.Image? CachedRecentThumbnail(string path, int size)
    {
        if (!_recentThumbnails.TryGetValue((path, size), out var entry))
            return null;
        if (entry.Stamp == SafeLastWrite(path))
            return entry.Image;
        _recentThumbnails.Remove((path, size));
        entry.Image.Dispose();
        return null;
    }

    /// <summary>Decodes whichever of <paramref name="recent"/> has no thumbnail yet, off the UI
    /// thread, then hands each to its row if the submenu is still showing it.</summary>
    private async void WarmRecentThumbnails(List<string>? recent = null, int? size = null)
    {
        if (_recentThumbnailsLoading || _recentsMenuItem is null)
            return;
        recent ??= ReadRecentCaptures();
        int px = size ?? MenuGlyphPixels(_recentsMenuItem.Owner?.DeviceDpi ?? 96);

        // Drop what fell off the list, so the cache never outgrows the menu.
        var keep = new HashSet<string>(recent, StringComparer.OrdinalIgnoreCase);
        foreach (var key in _recentThumbnails.Keys.Where(k => k.Size != px || !keep.Contains(k.Path)).ToList())
        {
            _recentThumbnails[key].Image.Dispose();
            _recentThumbnails.Remove(key);
        }

        List<string> missing = recent
            .Where(path => !HistoryService.IsVideo(path) && CachedRecentThumbnail(path, px) is null)
            .ToList();
        if (missing.Count == 0)
            return;

        _recentThumbnailsLoading = true;
        try
        {
            var loaded = await Task.Run(() => missing
                .AsParallel()
                .Select(path => (Path: path, Stamp: SafeLastWrite(path), Image: TryLoadThumbnail(path, px)))
                .ToList());
            foreach (var (path, stamp, image) in loaded)
            {
                if (image is null)
                    continue;
                if (_recentThumbnails.ContainsKey((path, px)))
                {
                    image.Dispose();
                    continue;
                }
                _recentThumbnails[(path, px)] = (stamp, image);
                if (_recentsMenuItem is null)
                    continue;
                foreach (WF.ToolStripItem row in _recentsMenuItem.DropDownItems)
                {
                    if (row.Tag is RecentCaptureRow r &&
                        string.Equals(r.Path, path, StringComparison.OrdinalIgnoreCase))
                        row.Image = image;
                }
            }
        }
        catch (Exception ex)
        {
            Log.Error("Loading tray menu thumbnails failed", ex);
        }
        finally
        {
            _recentThumbnailsLoading = false;
        }
    }

    private static DateTime SafeLastWrite(string path)
    {
        try { return File.GetLastWriteTimeUtc(path); }
        catch { return DateTime.MinValue; }
    }

    /// <summary>
    /// A <paramref name="size"/>-pixel square with the capture fitted inside it. Read from a
    /// copy in memory so the file is never held open (History can rename or delete it while
    /// the menu is up), and fitted rather than stretched: GetThumbnailImage(size, size)
    /// squashed every wide capture into a square.
    /// </summary>
    private static SD.Image? TryLoadThumbnail(string path, int size)
    {
        try
        {
            if (!File.Exists(path))
                return null;
            using var stream = new MemoryStream(File.ReadAllBytes(path));
            using var source = SD.Image.FromStream(stream, useEmbeddedColorManagement: false, validateImageData: false);
            double scale = Math.Min(size / (double)Math.Max(1, source.Width), size / (double)Math.Max(1, source.Height));
            int w = Math.Max(1, (int)Math.Round(source.Width * scale));
            int h = Math.Max(1, (int)Math.Round(source.Height * scale));
            var thumb = new SD.Bitmap(size, size, SD.Imaging.PixelFormat.Format32bppPArgb);
            using (var g = SD.Graphics.FromImage(thumb))
            {
                g.Clear(SD.Color.Transparent);
                g.InterpolationMode = SD.Drawing2D.InterpolationMode.HighQualityBicubic;
                g.PixelOffsetMode = SD.Drawing2D.PixelOffsetMode.Half;
                g.DrawImage(source, new SD.Rectangle((size - w) / 2, (size - h) / 2, w, h));
            }
            return thumb;
        }
        catch (Exception ex)
        {
            Log.Error($"Thumbnail for the tray menu failed ({Path.GetFileName(path)})", ex);
            return null;
        }
    }

    /// <summary>Open an image from disk straight into the editor.</summary>
    private void OpenImageFileFlow()
    {
        string? path = AskForImageFile("Open an image");
        if (path is not null)
            EditFromHistory(path);
    }

    /// <summary>Pin an image from disk to the screen — FastPinWindow already takes a bitmap.</summary>
    private async void PinFromFileFlow()
    {
        string? path = AskForImageFile("Pin an image to the screen");
        if (path is null)
            return;
        if (await LoadBitmapCopyAsync(path) is not SD.Bitmap bmp)
            return;
        try
        {
            var win = new FastPinWindow(bmp, _settings);
            PerfLog.TrackFirstShown(win, "pin window");
            win.Show();
        }
        catch (Exception ex)
        {
            bmp.Dispose();
            Log.Error("Pinning an opened image failed", ex);
            ShowBalloon("Pin to the screen", FriendlyError.For(ex), ToastSeverity.Error);
        }
    }

    private static string? AskForImageFile(string title)
    {
        try
        {
            using var dialog = new WF.OpenFileDialog
            {
                Title = title,
                Filter = "Images|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.tif;*.tiff;*.webp|All files|*.*",
                CheckFileExists = true,
            };
            return dialog.ShowDialog() == WF.DialogResult.OK ? dialog.FileName : null;
        }
        catch (Exception ex)
        {
            Log.Error("Opening the file picker failed", ex);
            return null;
        }
    }

    /// <param name="glyph">A Segoe Fluent codepoint for the capture verbs. Housekeeping rows
    /// pass none on purpose: an empty gutter is what visually demotes them.</param>
    /// <summary>The tray menu rows that change after the menu is built.</summary>
    internal sealed record TrayMenuParts(
        WF.ContextMenuStrip Menu,
        WF.ToolStripMenuItem DesktopIcons,
        WF.ToolStripMenuItem Recents,
        WF.ToolStripMenuItem Update,
        WF.ToolStripMenuItem RecentColors);

    /// <summary>
    /// The tray menu, laid out the way CleanShot X lays out its menu-bar menu: the everyday
    /// verbs at the top level, the rarer variants one level down. It used to be 32 flat rows,
    /// which at 150 % on a 1080p screen is taller than the work area, so WinForms put scroll
    /// arrows on it and the bottom of the list (History, Settings, Exit) was off screen.
    /// Static, with each row's action looked up by name, so the render audit can draw this
    /// menu rather than a stand-in.
    /// </summary>
    internal static TrayMenuParts BuildTrayMenu(Settings s, Func<string, Action> act) =>
        PopulateTrayMenu(new WF.ContextMenuStrip(), s, act);

    private static TrayMenuParts PopulateTrayMenu(WF.ContextMenuStrip menu, Settings s, Func<string, Action> act)
    {
        menu.Renderer = new DarkDropDown.DarkMenuRenderer();
        menu.ShowImageMargin = true;
        WF.ToolStripMenuItem Row(string text, string? shortcut, string id, string? glyph = null) =>
            MenuItem(text, shortcut, act(id), glyph);

        // Non-clickable header showing the running version — always visible at a glance.
        menu.Items.Add(new WF.ToolStripMenuItem(AppInfo.VersionLabel) { Enabled = false });
        menu.Items.Add(new WF.ToolStripSeparator());
        menu.Items.Add(Row("Capture region", s.HotkeyCaptureRegion, "capture-area", "\uE7C5"));
        menu.Items.Add(Row("Capture window", s.HotkeyCaptureWindow, "capture-window", "\uE737"));
        menu.Items.Add(Row("Capture fullscreen", s.HotkeyCaptureFullscreen, "capture-fullscreen", "\uE740"));
        menu.Items.Add(Row("Capture previous region", s.HotkeyCapturePrevious, "capture-previous", "\uE72C"));
        menu.Items.Add(Row("Capture fullscreen (self-timer)", s.HotkeySelfTimer, "self-timer", "\uE916"));
        menu.Items.Add(Row("All-in-one…", s.HotkeyAllInOne, "all-in-one", "\uE71D"));
        menu.Items.Add(Row("Measure on screen", s.HotkeyMeasure, "measure", "\uED5E"));
        menu.Items.Add(Row("Pick screen color", s.HotkeyPickColor, "pick-color", "\uEF3C"));
        var more = new WF.ToolStripMenuItem("More ways to capture") { Tag = "\uE712" };
        more.DropDownItems.Add(Row("Capture window with background", null, "capture-window-background", "\uE790"));
        more.DropDownItems.Add(Row("Capture display…", null, "capture-display", "\uE7F4"));
        more.DropDownItems.Add(Row("Capture region (self-timer)", null, "self-timer-region", "\uE916"));
        more.DropDownItems.Add(Row("Horizontal scrolling capture", null, "scroll-horizontal", "\uE8AB"));
        more.DropDownItems.Add(Row("Scrolling capture (upward)", null, "scroll-up", "\uE70E"));
        more.DropDownItems.Add(Row("Open clipboard image", s.HotkeyLoadClipboard, "clipboard", "\uE77F"));
        menu.Items.Add(more);
        menu.Items.Add(new WF.ToolStripSeparator());
        menu.Items.Add(Row("Record screen", s.HotkeyRecord, "record", "\uE714"));
        menu.Items.Add(Row("Record display…", null, "record-display", "\uE7F4"));
        menu.Items.Add(Row("Capture text (OCR)", s.HotkeyOcr, "ocr", "\uE8D2"));
        menu.Items.Add(Row("Scrolling capture", s.HotkeyScrolling, "scrolling", "\uE8CB"));
        menu.Items.Add(new WF.ToolStripSeparator());
        menu.Items.Add(Row("Open image…", null, "open-image", "\uE8E5"));
        menu.Items.Add(Row("Restore recently closed", null, "restore", "\uE7A7"));
        var desktopIcons = Row("Hide desktop icons", null, "desktop-icons", "\uE8B7");
        menu.Items.Add(desktopIcons);
        var pins = new WF.ToolStripMenuItem("Pins") { Tag = "\uE718" };
        pins.DropDownItems.Add(Row("Pin an image…", null, "pin-file"));
        pins.DropDownItems.Add(Row("Pin last screenshot", s.HotkeyPinLast, "pin-last"));
        pins.DropDownItems.Add(Row("Toggle pins visibility", s.HotkeyPinToggleVisibility, "pins-toggle"));
        pins.DropDownItems.Add(Row("Close all pins", s.HotkeyPinCloseAll, "pins-close"));
        pins.DropDownItems.Add(Row("Unlock pinned windows", null, "pins-unlock"));
        menu.Items.Add(pins);
        var recents = new WF.ToolStripMenuItem("Recent captures") { Tag = "\uE81C" };
        menu.Items.Add(recents);
        var recentColors = new WF.ToolStripMenuItem("Recent colors") { Tag = "\uEF3C" };
        menu.Items.Add(recentColors);
        menu.Items.Add(new WF.ToolStripSeparator());
        menu.Items.Add(Row("History…", s.HotkeyHistory, "history"));
        menu.Items.Add(Row("Settings…", null, "settings"));
        menu.Items.Add(new WF.ToolStripSeparator());
        // Dynamic "Update available" item — hidden until a check finds a newer release.
        var update = Row("Install update", null, "install-update");
        update.Visible = false;
        menu.Items.Add(update);
        menu.Items.Add(Row("Check for updates…", null, "check-updates"));
        menu.Items.Add(Row("About WinShot…", null, "about"));
        menu.Items.Add(Row("Exit", null, "exit"));
        return new TrayMenuParts(menu, desktopIcons, recents, update, recentColors);
    }

    private void PopulateRecentColors()
    {
        if (_recentColorsMenuItem is null) return;
        PopulateRecentColors(_recentColorsMenuItem, _screenColorHistory.Recent, OpenScreenColorResults,
            _tray?.ContextMenuStrip?.DeviceDpi ?? 96);
    }

    internal static void PopulateRecentColors(WF.ToolStripMenuItem menuItem, IEnumerable<SD.Color> colors,
        Action<SD.Color> openResults, int dpi)
    {
        foreach (var old in menuItem.DropDownItems.Cast<WF.ToolStripItem>().ToArray())
        {
            old.Image?.Dispose();
            old.Dispose();
        }
        var recent = colors.Take(8).ToList();
        if (recent.Count == 0)
        {
            menuItem.DropDownItems.Add(new WF.ToolStripMenuItem("No recent colors") { Enabled = false });
            return;
        }

        int swatchPx = MenuGlyphPixels(dpi > 0 ? dpi : 96);
        foreach (SD.Color color in recent)
        {
            SD.Color picked = color;
            string hex = ScreenColorFormats.Hex(picked);
            var item = new WF.ToolStripMenuItem(hex)
            {
                Image = CreateColorSwatchBitmap(picked, swatchPx),
                ImageScaling = WF.ToolStripItemImageScaling.None,
            };
            item.Click += (_, _) => openResults(picked);
            menuItem.DropDownItems.Add(item);
        }
    }

    private void OpenScreenColorResults(SD.Color color)
    {
        var target = MonitorPlacement.Active();
        var results = ColorResultsWindow(target);
        results.Display(color, _screenColorHistory.Recent);
        results.PresentOn(target.WorkingArea);
    }

    private static SD.Bitmap CreateColorSwatchBitmap(SD.Color color, int size)
    {
        var bmp = new SD.Bitmap(size, size, SD.Imaging.PixelFormat.Format32bppArgb);
        using var g = SD.Graphics.FromImage(bmp);
        g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
        g.Clear(SD.Color.Transparent);
        float pad = Math.Max(1.5f, size * 0.14f);
        float d = Math.Max(4f, size - (pad * 2f));
        using var fill = new SD.SolidBrush(color);
        g.FillEllipse(fill, pad, pad, d, d);
        using var pen = new SD.Pen(SD.Color.FromArgb(90, 255, 255, 255), 1f);
        g.DrawEllipse(pen, pad, pad, d, d);
        return bmp;
    }

    private TimeSpan? _recordingElapsed;

    private void RefreshTrayRecordingRows(WF.ContextMenuStrip menu)
    {
        bool recording = _recording is { IsRecording: true };
        if (!recording)
        {
            if (_recordingStatusMenuItem is not null)
            {
                menu.Items.Remove(_recordingStatusMenuItem);
                _recordingStatusMenuItem.Dispose();
                _recordingStatusMenuItem = null;
            }
            if (_stopRecordingMenuItem is not null)
            {
                menu.Items.Remove(_stopRecordingMenuItem);
                _stopRecordingMenuItem.Dispose();
                _stopRecordingMenuItem = null;
            }
            return;
        }

        string statusText = _recordingElapsed is TimeSpan t
            ? $"Status: Recording {(int)t.TotalMinutes:00}:{t.Seconds:00}"
            : "Status: Recording";

        if (_recordingStatusMenuItem is null)
        {
            _recordingStatusMenuItem = new WF.ToolStripMenuItem(statusText) { Enabled = false };
            menu.Items.Insert(1, _recordingStatusMenuItem);
        }
        else
        {
            _recordingStatusMenuItem.Text = statusText;
        }

        if (_stopRecordingMenuItem is null)
        {
            _stopRecordingMenuItem = MenuItem("Stop recording", _settings.Current.HotkeyRecord, RecordFlow, "\uE71A");
            menu.Items.Insert(2, _stopRecordingMenuItem);
        }
    }

    /// <summary>What each tray row does; any name not listed is a capture command.</summary>
    private Action TrayAction(string id) => id switch
    {
        "record" => () => RecordFlow(),
        "record-display" => () => RecordDisplayFlow(),
        "clipboard" => () => LoadClipboardImageFlow(),
        "open-image" => () => OpenImageFileFlow(),
        "pin-file" => () => PinFromFileFlow(),
        "restore" => () => RestoreLastFlow(),
        "desktop-icons" => () => ToggleDesktopIcons(),
        "history" => () => OpenHistory(),
        "settings" => () => OpenSettings(),
        "pin-last" => () => PinLastFlow(),
        "pins-toggle" => () => TogglePinsFlow(),
        "pins-close" => () => ClosePinsFlow(),
        "pins-unlock" => () => FastPinWindow.UnlockAllPins(),
        "install-update" => () => _ = InstallPendingUpdateAsync(),
        "check-updates" => () => _ = CheckForUpdatesFlowAsync(),
        "about" => () => OpenAbout(),
        "exit" => () => Shutdown(),
        _ => () => QueueCaptureCommand(id),
    };

    private static WF.ToolStripMenuItem MenuItem(
        string text, string? shortcut, Action onClick, string? glyph = null)
    {
        var item = new WF.ToolStripMenuItem(text)
        {
            ShortcutKeyDisplayString = shortcut,
            // The glyph rides on the item so ScaleMenuGlyphs can re-render it at whatever
            // DPI the menu is opening on; the raster itself is made there, not here.
            Tag = glyph,
        };
        item.Click += (_, _) => onClick();
        return item;
    }

    /// <summary>
    /// Rasterizes the menu's glyphs for the DPI the strip is on right now. WinForms scales
    /// the row's font and height for us and does nothing for a bitmap, so a fixed 16 px
    /// raster sat next to text that had grown to 24 px on Isaiah's 150 % primary — the
    /// AutoScaleMode.Dpi landmine on a new surface. Both the bitmap and the point size come
    /// off <see cref="WF.Control.DeviceDpi"/>, and ImageScalingSize is set to match so the
    /// strip does not bilinearly resample what we just drew at the right size.
    /// </summary>
    private static void ScaleMenuGlyphs(WF.ContextMenuStrip menu)
    {
        int dpi = menu.DeviceDpi <= 0 ? 96 : menu.DeviceDpi;
        ScaleMenuGlyphs(menu, dpi);
    }

    /// <summary>Submenus open on the same monitor as the menu they hang off, so they take its
    /// DPI rather than their own, which is not known until they are shown.</summary>
    internal static void ScaleMenuGlyphs(WF.ToolStrip strip, int dpi)
    {
        int size = MenuGlyphPixels(dpi);
        strip.ImageScalingSize = new SD.Size(size, size);
        foreach (WF.ToolStripItem item in strip.Items)
        {
            if (item.Tag is string glyph && glyph.Length > 0)
                item.Image = RenderMenuGlyph(glyph, dpi);
            if (item is WF.ToolStripMenuItem { HasDropDownItems: true } parent)
                ScaleMenuGlyphs(parent.DropDown, dpi);
        }
    }

    /// <summary>16 DIP in device pixels. The tray menu is a WinForms surface, so nothing
    /// scales a bitmap for us — 16 device px sat beside text WinForms had already grown to
    /// ~24 on a 150 % monitor.</summary>
    internal static int MenuGlyphPixels(int dpi) => Math.Max(16, (int)Math.Round(16 * dpi / 96.0));

    private static readonly Dictionary<(string Glyph, int Dpi), SD.Image> MenuGlyphCache = new();

    /// <summary>A monoline glyph for the menu's left gutter, 16 DIP at <paramref name="dpi"/>,
    /// cached for the process per size — a cache keyed by glyph alone hands a 100 % raster to
    /// a 150 % monitor the moment the menu opens on one.</summary>
    private static SD.Image? RenderMenuGlyph(string glyph, int dpi)
    {
        if (MenuGlyphCache.TryGetValue((glyph, dpi), out SD.Image? cached))
            return cached;
        try
        {
            int size = MenuGlyphPixels(dpi);
            var bmp = new SD.Bitmap(size, size, SD.Imaging.PixelFormat.Format32bppArgb);
            using (var g = SD.Graphics.FromImage(bmp))
            {
                g.Clear(SD.Color.Transparent);
                // AntiAliasGridFit, not ClearType: subpixel AA needs an opaque ground to
                // blend against, and this bitmap is transparent — the glyph edges would come
                // back colour-fringed with partial alpha. It is also the only text rendering
                // hint the rest of the app uses.
                g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
                // A point size renders at the Graphics' DPI, and a bitmap's is always 96 —
                // so the glyph has to be told to grow, exactly like the box around it.
                using var font = ThemePalette.IconFont(ThemePalette.TextBodyPt * dpi / 96f);
                using var brush = new SD.SolidBrush(ThemePalette.TextPrimary);
                using var format = new SD.StringFormat
                {
                    Alignment = SD.StringAlignment.Center,
                    LineAlignment = SD.StringAlignment.Center,
                };
                g.DrawString(glyph, font, brush, new SD.RectangleF(0, 0, size, size), format);
            }
            MenuGlyphCache[(glyph, dpi)] = bmp;
            return bmp;
        }
        catch (Exception ex)
        {
            Log.Error("Tray menu glyph could not be rendered", ex);
            return null;
        }
    }

    private System.Windows.Threading.DispatcherTimer? _hotkeyRetryTimer;
    private int _hotkeyRetryCount;
    private const int MaxHotkeyRetries = 5;

    private void RegisterHotkeys() => RegisterHotkeysCore(isRetry: false);

    private void RegisterHotkeysCore(bool isRetry)
    {
        if (_hotkeys is null) return;
        if (!isRetry) _hotkeyRetryCount = 0;
        HandleRegistrationFailures(_hotkeys.RegisterAll(_settings.Current, DispatchHotkey));
    }

    private void HandleRegistrationFailures(List<string> failed)
    {
        if (failed.Count == 0)
        {
            _hotkeyRetryTimer?.Stop();
            _hotkeyRetryCount = 0;
            return;
        }

        // A failure here is usually transient — e.g. a previous WinShot instance was still dying
        // (and still held the hotkey) when this one started during a silent self-update. Retry a
        // few times so the hotkeys self-heal instead of staying dead until a manual restart; only
        // warn the user once we've genuinely given up.
        if (_hotkeyRetryCount < MaxHotkeyRetries)
        {
            _hotkeyRetryCount++;
            Log.Info($"Hotkey registration incomplete ({failed.Count} failed); retry {_hotkeyRetryCount}/{MaxHotkeyRetries} in 2s");
            _hotkeyRetryTimer ??= CreateHotkeyRetryTimer();
            _hotkeyRetryTimer.Stop();
            _hotkeyRetryTimer.Start();
            return;
        }

        _hotkeyRetryTimer?.Stop();
        // Listing eight "Ctrl+Shift+1"-style gestures runs past what the toast body shows, and
        // the case that actually happens — a previous WinShot still holding them after a
        // self-update — is the long one, so the tail that got cut was the hotkeys themselves.
        // Past a couple, the count plus where to fix them is the message that fits.
        ShowBalloon(
            "Some hotkeys unavailable",
            failed.Count <= 3
                ? string.Join(", ", failed)
                : $"{failed.Count} shortcuts are in use by other apps — see Settings > Shortcuts.",
            ToastSeverity.Error);
    }

    internal void DispatchHotkey(string command)
    {
        EnsureCommandHooks();
        TrayAction(command)();
    }

    internal IEnumerable<string> BindableCommandIdsForTest() =>
        StartupBindings.BindableCommands().Select(c => c.Id);

    private System.Windows.Threading.DispatcherTimer CreateHotkeyRetryTimer()
    {
        var timer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
        timer.Tick += (_, _) =>
        {
            timer.Stop();
            RegisterHotkeysCore(isRetry: true);
        };
        return timer;
    }

    // ---- winshot:// command routing ----

    internal void OnCommandReceived(string raw)
    {
        string? cmd = CommandServer.ParseCommand(raw);
        if (cmd is null)
            return;
        CaptureCommandOptions options = CommandServer.ParseOptions(raw);
        Dispatcher.BeginInvoke(() => RunCommand(cmd, options));
    }

    private void RunCommand(string cmd, CaptureCommandOptions? options = null)
    {
        EnsureCommandHooks();
        options ??= CaptureCommandOptions.None;

        if (IsCaptureCommand(cmd))
        {
            if (options.DelaySeconds > 0)
                RunDelayedCaptureCommand(cmd, options);
            else
                QueueCaptureCommand(cmd, options.Then);
            return;
        }

        // Explorer "Open with" (or winshot edit:<path>) — open the image in the editor.
        if (cmd.StartsWith("edit:", StringComparison.OrdinalIgnoreCase))
        {
            OpenEditorForFile(cmd["edit:".Length..]);
            return;
        }

        switch (cmd)
        {
            case "record": RecordFlow(); break;
            case "load-clipboard": LoadClipboardImageFlow(options.Then); break;
            case "record-display": RecordDisplayFlow(); break;
            case "history": OpenHistory(); break;
            case "settings": OpenSettings(); break;
            case "restore-last": RestoreLastFlow(); break;
            case "exit": Shutdown(); break;
        }
    }

    internal static bool IsCaptureCommand(string cmd) => cmd is
        "capture-area" or "capture-window" or "capture-fullscreen" or "capture-display" or "capture-previous" or
        "capture-window-background" or
        "all-in-one" or "ocr" or "measure" or "pick-color" or "scrolling" or "scroll-horizontal" or "scroll-up" or
        "self-timer" or "self-timer-region"
        || cmd.StartsWith("scroll-region:", StringComparison.OrdinalIgnoreCase);

    private bool _delayedCountdownActive;

    /// <summary>
    /// Counts the delay down on screen rather than sleeping: <c>?delayed=5</c> means the user
    /// is arranging something, and a countdown they can watch is the difference between a
    /// timer and an app that has hung. The ring is click-through and never activates, so it
    /// cannot be cancelled — Escape goes to whatever is underneath it, which is the point of
    /// a countdown you can keep working during. Runs outside the capture guard so the command
    /// still queues normally when the count reaches zero, and takes a guard of its own so two
    /// links cannot stack two rings — the second capture would be dropped by the capture
    /// guard anyway, leaving the user watching a countdown that produced nothing.
    /// </summary>
    private async void RunDelayedCaptureCommand(string cmd, CaptureCommandOptions options)
    {
        if (_captureInProgress || _delayedCountdownActive || _recording?.SelectionUiActive == true) return;
        _delayedCountdownActive = true;
        try
        {
            if (!await FastSelfTimerWindow.RunAsync(options.DelaySeconds))
                return;
        }
        catch (Exception ex)
        {
            Log.Error("Delayed capture countdown failed", ex);
        }
        finally
        {
            _delayedCountdownActive = false;
        }
        QueueCaptureCommand(cmd, options.Then);
    }

    // One pending slot. Never interrupt a recording or a committed save. A
    // replacement waits for the existing selector to park and release its frame.
    private bool QueueCaptureCommand(string cmd, PostCaptureSet? thenOverride = null)
    {
        if (_recording?.SelectionUiActive == true) return false;
        if (!_captureInProgress && cmd != "pick-color")
            _captureSourceApp = FileNamer.GetForegroundInfo().App;
        _pendingCaptureCommand = cmd;
        _queuedThen = thenOverride;
        _queuedFrame?.Dispose();
        _queuedFrame = _incomingFrame;
        _incomingFrame = null;
        var cancel = _cancelSelector;
        _cancelSelector = null;
        cancel?.Invoke();
        if (!_captureInProgress) SchedulePendingCaptureDrain();
        return true;
    }

    private void ExecuteCaptureCommand(string cmd)
    {
        if (cmd != "pick-color")
            BorderlessCaptureAccess.RequestOnce();
        switch (cmd)
        {
            case "capture-area": CaptureRegionFlow(); break;
            case "capture-window": CaptureRegionFlow(mode: FastRegionSelectorDialog.SelectorMode.Window); break;
            case "capture-fullscreen": CaptureFullscreenFlow(); break;
            case "capture-display": CaptureDisplayFlow(); break;
            case "capture-previous": CapturePreviousFlow(); break;
            case "capture-window-background": CaptureRegionFlow(PostCaptureAction.Background, FastRegionSelectorDialog.SelectorMode.Window); break;
            case "all-in-one": AllInOneFlow(); break;
            case "ocr": OcrFlow(); break;
            case "measure": MeasureFlow(); break;
            case "pick-color": PickColorFlow(); break;
            case "scrolling": ScrollingFlow(); break;
            case "scroll-horizontal":
            case "scroll-up":
                ScrollingFlow(ScrollCaptureCommand.DirectionForCommand(cmd),
                    ScrollCaptureCommand.ReverseForCommand(cmd));
                break;
            case "self-timer": CaptureFullscreenTimerFlow(); break;
            case "self-timer-region": CaptureRegionFlow(delaySeconds: _settings.Current.SelfTimerSeconds); break;
            // Automation hook (CleanShot's cleanshot://scrolling-capture analog):
            // scroll-region:x,y,w,h[,auto][,save] — physical screen coords, no selector.
            case var c when c.StartsWith("scroll-region:", StringComparison.OrdinalIgnoreCase):
                ScrollRegionFlow(c);
                break;
        }
    }

    /// <summary>Scripted scrolling capture over an explicit screen region — used by the
    /// automated capture tests and external automation. "auto" starts Auto-Scroll
    /// immediately; "save" writes the result silently instead of the configured action.</summary>
    private void ScrollRegionFlow(string cmd) => RunCaptureFlow(
        "Scripted scrolling capture failed", "Scrolling capture failed", async () =>
        {
            var parts = cmd["scroll-region:".Length..].Split(',', StringSplitOptions.TrimEntries);
            if (parts.Length < 4 ||
                !int.TryParse(parts[0], out int x) || !int.TryParse(parts[1], out int y) ||
                !int.TryParse(parts[2], out int w) || !int.TryParse(parts[3], out int h))
            {
                ShowBalloon("Scrolling capture", "Bad scroll-region command (need x,y,w,h).", ToastSeverity.Error);
                return;
            }
            bool auto = parts.Contains("auto", StringComparer.OrdinalIgnoreCase);
            bool save = parts.Contains("save", StringComparer.OrdinalIgnoreCase);
            TimeSpan? stop = null;
            foreach (var p in parts)
            {
                if (p.StartsWith("stop=", StringComparison.OrdinalIgnoreCase) && int.TryParse(p[5..], out int s))
                    stop = TimeSpan.FromSeconds(s);
            }

            var region = new SD.Rectangle(x, y, w, h);
            // "probe" opts the rig into the same pane scoping the interactive flow gets;
            // default stays deterministic for the existing automated tests.
            bool paneScoped = false;
            if (parts.Contains("probe", StringComparer.OrdinalIgnoreCase))
            {
                var requested = region;
                region = await Task.Run(() =>
                {
                    var center = new SD.Point(region.X + region.Width / 2, region.Y + region.Height / 2);
                    PaneInfo? hint = ScrollPaneDetector.FromPoint(center, TimeSpan.FromMilliseconds(700));
                    return ScrollProbe.Refine(region, hint);
                });
                paneScoped = region != requested;
            }

            var (stitched, cancelled) = await ScrollingStatusWindow.Run(region, null, autoStart: auto, autoStop: stop, paneScoped: paneScoped);
            if (stitched is not null)
                await HandleCapture(stitched, save ? PostCaptureAction.Save : null, HistoryCaptureKind.Scrolling, region);
            else if (!cancelled)
                ShowEmptyScrollToast(region);
        });

    /// <summary>Takes the URL's <c>?then=</c> set once; null for every capture that did not
    /// come from a URL carrying one.</summary>
    private PostCaptureSet? TakeThenOverride()
    {
        PostCaptureSet? then = _pendingThenOverride;
        _pendingThenOverride = null;
        return then;
    }

    private void FinishCaptureFlow()
    {
        _cancelSelector = null;
        _captureInProgress = false;
        // A cancelled flow never reached HandleCapture; drop its override with it.
        _pendingThenOverride = null;
        MemoryCleanup.Request();
        ResumeAfterCaptureFlow();
        SchedulePendingCaptureDrain();
    }

    /// <summary>
    /// Shared envelope for every capture flow: the single-capture-in-progress guard, one
    /// failure funnel (log + balloon), and the guaranteed FinishCaptureFlow release. The
    /// guard runs synchronously before the first await, so the pending slot can replace a selector safely. Fire-and-forget (async void) to match the
    /// hotkey/tray/pipe callers; exceptions surface through <paramref name="body"/>'s Task
    /// and are caught here rather than lost to the sync context.
    /// </summary>
    private async void RunCaptureFlow(string failureLog, string failureBalloon, Func<Task> body)
    {
        // The recording chooser/selector counts as an active capture UI: letting a second
        // full-screen selector open on top made the two overlays z-order-fight at 66 fps.
        if (_captureInProgress || _recording?.SelectionUiActive == true)
        {
            // FinishCaptureFlow is the only thing that runs the pending restore, and this return
            // never reaches it. A flow that IS in progress will run it on its own way out; with
            // nothing in progress, nothing ever would — History would stay hidden with no way
            // back but the hotkey.
            if (!_captureInProgress) ResumeAfterCaptureFlow();
            return;
        }
        _captureInProgress = true;
        try
        {
            await body();
        }
        catch (Exception ex)
        {
            Log.Error(failureLog, ex);
            ShowBalloon(failureBalloon, FriendlyError.For(ex), ToastSeverity.Error);
        }
        finally
        {
            FinishCaptureFlow();
        }
    }

    /// <summary>Whoever stepped out of the frame for a capture comes back now — whether the user
    /// took one, pressed Escape, or the command was dropped before a flow ever started.</summary>
    private void ResumeAfterCaptureFlow()
    {
        Action? after = _afterCaptureFlow;
        _afterCaptureFlow = null;
        after?.Invoke();
    }

    private void SchedulePendingCaptureDrain()
    {
        if (_pendingCaptureDrainActive) return;
        _pendingCaptureDrainActive = true;
        _ = DrainPendingCaptureCommandAsync();
    }

    private async Task DrainPendingCaptureCommandAsync()
    {
        try
        {
            await Dispatcher.InvokeAsync(() =>
            {
                if (_captureInProgress || _pendingCaptureCommand is not string cmd) return;
                _pendingCaptureCommand = null;
                _pendingThenOverride = _queuedThen;
                _queuedThen = null;
                _activeFrame = _queuedFrame;
                _queuedFrame = null;
                try { ExecuteCaptureCommand(cmd); }
                finally { _activeFrame?.Dispose(); _activeFrame = null; }
            });
        }
        finally
        {
            _pendingCaptureDrainActive = false;
            if (_pendingCaptureCommand is not null && !_captureInProgress)
                SchedulePendingCaptureDrain();
        }
    }

    // ---- Capture flows ----

    private void CaptureRegionFlow(
        string? postCaptureActionOverride = null,
        FastRegionSelectorDialog.SelectorMode mode = FastRegionSelectorDialog.SelectorMode.Area,
        int delaySeconds = 0) => RunCaptureFlow(
        "Region capture failed", "Capture failed", async () =>
        {
            var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
            selector.InitialFrame = _activeFrame;
            _cancelSelector = selector.Cancel;
            PerfLog.TrackFirstShown(selector, mode == FastRegionSelectorDialog.SelectorMode.Window ? "capture-window selector" : "capture-area selector");
            try
            {
                if (await selector.ShowAsync(mode, elementHover: mode == FastRegionSelectorDialog.SelectorMode.Area) == WF.DialogResult.OK &&
                    selector.SelectedRegionPx is SD.Rectangle region)
                {
                    // A delayed capture must photograph what the screen looks like AFTER the
                    // countdown, so the frozen crop taken at confirm time is exactly wrong for it.
                    SD.Bitmap? frozenCrop = SelfTimerOptions.ShouldRunDelay(delaySeconds)
                        ? null
                        : selector.TakeCapturedRegion();
                    if (frozenCrop is null)
                    {
                        await WaitForOverlayDismissAsync();
                        if (SelfTimerOptions.ShouldRunDelay(delaySeconds)
                            && !await FastSelfTimerWindow.RunAsync(delaySeconds, ToScreenRect(region)))
                            return;
                        frozenCrop = await CaptureSelectedRegionAsync(region, "capture-area");
                    }
                    frozenCrop = MaskSelectedWindow(selector, region, frozenCrop);
                    // selector.Mode, not the mode we ASKED for: Space flips Area<->Window
                    // mid-session, so a capture-window run that ended as a hand-drawn
                    // rectangle used to come back floating on the wallpaper with 48 px of
                    // window padding and a mockup shadow — and with the wallpaper backdrop
                    // the default, that fired with no opt-in at all.
                    if (selector.Mode == FastRegionSelectorDialog.SelectorMode.Window &&
                        postCaptureActionOverride is null &&
                        !selector.BareBackgroundRequested &&
                        WindowBackdrop.IsEnabled(_settings.Current.WindowCaptureBackground))
                    {
                        // Off the dispatcher, like every other capture step here: decoding
                        // the wallpaper and compositing the shadow cost ~200 ms, and running
                        // them inline froze the UI thread between the overlay closing and the
                        // card appearing — which reads as capture latency and stalls any
                        // motion in flight.
                        SD.Bitmap bare = frozenCrop;
                        (SD.Bitmap image, bool composed) result =
                            await RunCaptureWorkAsync(() => ComposeWindowBackdrop(bare));
                        frozenCrop = result.image;
                        if (!result.composed)
                        {
                            // The user asked for a composite and got something else, so this
                            // is the degraded-outcome glyph, not a neutral notice. The
                            // capture itself is not lost, which is what the copy says.
                            ShowBalloon("Window capture",
                                "Saved the bare window — the backdrop could not be drawn.",
                                ToastSeverity.Error);
                        }
                    }
                    // SelectedRegionPx is virtual-screen relative; the editor's target rect is
                    // in real screen coordinates, which differ by the virtual origin on any
                    // layout with a monitor above or left of the primary.
                    await HandleCapture(frozenCrop, postCaptureActionOverride,
                        originScreenRect: ToScreenRect(region));
                }
            }
            finally
            {
                _cancelSelector = null;
                FastRegionSelectorDialog.Return(selector);
            }
        });

    /// <summary>
    /// A bare region capture for the editor's "Add capture": the same selector as
    /// capture-area, but the result comes back to the caller instead of going through the
    /// after-capture actions — it is being added to an open canvas, not captured afresh.
    ///
    /// That return value is why this cannot BE a <see cref="RunCaptureFlow"/>, but it still
    /// takes that flow's guard: a global capture hotkey pressed while Add capture's selector
    /// is up opened a SECOND full-screen layered selector on top of it, which is the 66 fps
    /// z-order fight the guard exists to prevent — with the editor hidden behind both and no
    /// way back until each is dismissed in turn. Null is "nothing added", which the editor
    /// already handles.
    /// </summary>
    private async Task<SD.Bitmap?> CaptureRegionForEditorAsync()
    {
        if (_captureInProgress || _recording?.SelectionUiActive == true) return null;
        _captureInProgress = true;
        var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
        _cancelSelector = selector.Cancel;
        try
        {
            if (await selector.ShowAsync(FastRegionSelectorDialog.SelectorMode.Area, elementHover: true)
                    != WF.DialogResult.OK ||
                selector.SelectedRegionPx is not SD.Rectangle region)
                return null;

            SD.Bitmap? crop = selector.TakeCapturedRegion();
            if (crop is null)
            {
                await WaitForOverlayDismissAsync();
                crop = await CaptureSelectedRegionAsync(region, "add-capture");
            }
            return MaskSelectedWindow(selector, region, crop);
        }
        finally
        {
            FastRegionSelectorDialog.Return(selector);
            FinishCaptureFlow();
        }
    }

    private SD.Bitmap MaskSelectedWindow(FastRegionSelectorDialog selector, SD.Rectangle region, SD.Bitmap crop)
    {
        return CaptureService.MaskWindowCapture(crop, selector.SelectedWindow, ToScreenRect(region),
            _settings.Current.TrimWindowShadow);
    }

    /// <summary>
    /// Puts a captured window on its backdrop, off the UI thread. Failure here must never
    /// lose the capture, so a broken wallpaper or an out-of-memory canvas returns the bare
    /// shot with <c>composed: false</c>, which the caller turns into one info line — the user
    /// asked for a composite and would otherwise get a different image with no explanation.
    /// </summary>
    private (SD.Bitmap Image, bool Composed) ComposeWindowBackdrop(SD.Bitmap window)
    {
        try
        {
            SD.Bitmap composed = WindowBackdrop.ComposeOnWallpaper(
                window, WindowBackdrop.PaddingFor(_settings.Current.WindowCapturePadding));
            window.Dispose();
            return (composed, true);
        }
        catch (Exception ex)
        {
            Log.Error("Window backdrop could not be composed; saving the bare window", ex);
            return (window, false);
        }
    }

    /// <summary>
    /// PixelSnap-style measurement over a frozen screen. It ends like any other capture flow
    /// because it can: clicking a measurement pill captures the object that was measured, so
    /// the mode is both a ruler and a way to frame a shot.
    /// </summary>
    private void MeasureFlow() => RunCaptureFlow(
        "Measure mode failed", "Measure failed", async () =>
        {
            var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
            selector.InitialFrame = _activeFrame;
            _cancelSelector = selector.Cancel;
            PerfLog.TrackFirstShown(selector, "measure selector");
            try
            {
                if (await selector.ShowAsync(FastRegionSelectorDialog.SelectorMode.Measure) == WF.DialogResult.OK &&
                    selector.SelectedRegionPx is SD.Rectangle region)
                {
                    SD.Bitmap? frozenCrop = selector.TakeCapturedRegion();
                    if (frozenCrop is null)
                    {
                        await WaitForOverlayDismissAsync();
                        frozenCrop = await CaptureSelectedRegionAsync(region, "measure");
                    }
                    await HandleCapture(frozenCrop, originScreenRect: ToScreenRect(region));
                }
            }
            finally
            {
                _cancelSelector = null;
                FastRegionSelectorDialog.Return(selector);
            }
        });

    private void PickColorFlow() => RunCaptureFlow(
        "Screen color pick failed", "Pick color failed", async () =>
        {
            var previousResults = _screenColorResults is { IsPresented: true } ? _screenColorResults : null;
            LiveScreenColorPicker.Pick pick = default;
            try
            {
                previousResults?.HideResults();
                _liveColorPicker ??= new LiveScreenColorPicker();
                _cancelSelector = _liveColorPicker.Cancel;
                var live = await _liveColorPicker.PickAsync();
                _cancelSelector = null;
                pick = live.Available ? live : await PickColorFromSnapshotAsync();
            }
            finally
            {
                if (pick.Color is null && previousResults is not null && ReferenceEquals(_screenColorResults, previousResults))
                {
                    previousResults.ShowResults();
                }
            }

            if (pick.Color is not SD.Color color || pick.Point is not SD.Point point)
                return;

            long startingResults = Stopwatch.GetTimestamp();
            string copyText = pick.CopyCmyk ? ScreenColorFormats.Cmyk(color) : ScreenColorFormats.Hex(color);
            var copy = CaptureService.CopyColorTextAsync(copyText);
            var recentColors = _screenColorHistory.Remember(color, save: false);

            long startingDisplay = Stopwatch.GetTimestamp();
            ScreenColorResultsWindow results;
            try
            {
                var target = MonitorPlacement.FromScreen(WF.Screen.FromPoint(point));
                results = ColorResultsWindow(target);
                results.Display(color, recentColors);
                long startingShow = Stopwatch.GetTimestamp();
                results.PresentOn(target.WorkingArea);
                int resultsMs = (int)Stopwatch.GetElapsedTime(startingResults).TotalMilliseconds;
                if (resultsMs > 80)
                    Log.Info($"Perf color results show: {resultsMs} ms (history {(int)Stopwatch.GetElapsedTime(startingResults, startingDisplay).TotalMilliseconds}, rows {(int)Stopwatch.GetElapsedTime(startingDisplay, startingShow).TotalMilliseconds}, window {(int)Stopwatch.GetElapsedTime(startingShow).TotalMilliseconds})");
            }
            finally
            {
                _screenColorHistory.SavePending();
            }
            await results.FinishInitialCopyAsync(copyText, copy);
        });

    private ScreenColorResultsWindow ColorResultsWindow(MonitorPlacement target) =>
        _screenColorResults = ScreenColorResultsWindow.Acquire(_screenColorResults, target,
            PickColorFlow, () => SettingsWindow.Show(_settings).ShowColorPickerShortcut());

    private async Task<LiveScreenColorPicker.Pick> PickColorFromSnapshotAsync()
    {
        await WaitForOverlayDismissAsync();
        var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
        try
        {
            _cancelSelector = selector.Cancel;
            var result = await selector.ShowAsync(FastRegionSelectorDialog.SelectorMode.Color);
            if (result == WF.DialogResult.Abort)
                throw new InvalidOperationException("WinShot could not read the screen.");
            return result == WF.DialogResult.OK
                ? new(true, selector.SelectedColor, selector.SelectedColorPoint)
                : new(true, null);
        }
        finally { _cancelSelector = null; FastRegionSelectorDialog.Return(selector); }
    }

    /// <summary>
    /// Opens whatever image is on the clipboard in the editor. Editing a picture someone
    /// pasted to you used to mean saving it to a file first — nothing in the app read an
    /// image out of the clipboard at all.
    /// </summary>
    private void LoadClipboardImageFlow(PostCaptureSet? thenOverride = null) => RunCaptureFlow(
        "Open clipboard image failed", "Could not open the clipboard image", async () =>
        {
            SD.Bitmap? image = await RunCaptureWorkAsync(ClipboardImage.TryRead);
            if (image is null)
            {
                ShowBalloon("Open clipboard image", "There is no image on the clipboard.",
                    ToastSeverity.Info, holdLong: true);
                return;
            }
            if (thenOverride is { } overrideSet)
                await HandleCapture(image, actionsOverride: overrideSet);
            else
                await HandleCapture(image, PostCaptureAction.Edit);
        });

    private void CaptureFullscreenFlow() => RunCaptureFlow(
        "Fullscreen capture failed", "Capture failed", async () =>
        {
            var sw = Stopwatch.StartNew();
            var frozen = _settings.Current.HideDesktopIconsDuringCapture ? null : _activeFrame?.Read(CaptureService.VirtualScreen);
            var capture = frozen is null ? await RunCaptureWorkAsync(CaptureDesktopRespectingSettings)
                : WithCursorIfWanted(frozen, CaptureService.VirtualScreen);
            LogPerf("capture-fullscreen screen grab", sw);
            await HandleCapture(capture, originScreenRect: CaptureService.VirtualScreen);
        });

    private void CaptureFullscreenTimerFlow() => RunCaptureFlow(
        "Self-timer capture failed", "Capture failed", async () =>
        {
            if (!await FastSelfTimerWindow.RunAsync(_settings.Current.SelfTimerSeconds))
                return;
            var sw = Stopwatch.StartNew();
            var capture = await RunCaptureWorkAsync(CaptureDesktopRespectingSettings);
            LogPerf("self-timer screen grab", sw);
            await HandleCapture(capture, originScreenRect: CaptureService.VirtualScreen);
        });

    private void CaptureDisplayFlow() => RunCaptureFlow(
        "Display capture failed", "Capture failed", async () =>
        {
            if (FastDisplayPickerDialog.ChooseDisplays(forRecording: false) is { Length: > 0 } picked)
            {
                // Multiple picked displays screenshot as the union rectangle.
                SD.Rectangle r = picked.Aggregate(SD.Rectangle.Union);
                var sw = Stopwatch.StartNew();
                var capture = await RunCaptureWorkAsync(() => CaptureScreenRegionRespectingSettings(r));
                LogPerf("capture-display screen grab", sw);
                await HandleCapture(capture, originScreenRect: r);
            }
        });

    private void CapturePreviousFlow() => RunCaptureFlow(
        "Capture-previous failed", "Capture failed", async () =>
        {
            if (PreviousRegion.TryParse(_settings.Current.LastCaptureRegion, out SD.Rectangle r))
            {
                var sw = Stopwatch.StartNew();
                var capture = await RunCaptureWorkAsync(() => CaptureScreenRegionRespectingSettings(r));
                LogPerf("capture-previous screen grab", sw);
                await HandleCapture(capture, originScreenRect: r);
            }
            else
                // Info, not Error: nothing went wrong, a prerequisite is simply not met yet —
                // the same shape as OCR's "Nothing found", which for the same reason does not
                // wear a red glyph. The long dwell is what gives the sentence time to read.
                ShowBalloon("Capture previous region", "No previous region yet — capture a region first.", ToastSeverity.Info, holdLong: true);
        });

    private void AllInOneFlow() => RunCaptureFlow(
        "All-in-one capture failed", "Capture failed", async () =>
        {
            AllInOneAction action;
            IntPtr selectedWindow;
            SD.Rectangle regionPx;
            SD.Bitmap? captured = null;
            bool measureRequested = false;

            var selector = FastAllInOneSelectorDialog.Rent(CreateWindowListTask, _settings);
            try
            {
                selector.InitialFrame = _activeFrame;
                _cancelSelector = selector.Cancel;
                PerfLog.TrackFirstShown(selector, "all-in-one selector");
                WF.DialogResult result = await selector.ShowAsync();
                // Measure leaves All-In-One rather than acting on a region, so it is decided
                // before the region is: there is no rectangle to hand on.
                if (selector.SelectedAction == AllInOneAction.Measure)
                {
                    measureRequested = true;
                    return;
                }
                if (result != WF.DialogResult.OK || selector.SelectedRegionPx is not SD.Rectangle rp)
                    return;

                action = selector.SelectedAction;
                selectedWindow = selector.SelectedWindow;
                regionPx = rp;
                // Screen-freeze: prefer the crop from the frozen snapshot the user framed
                // against (same as the region selector) — must be taken before Return()
                // disposes it. Fall back to a live grab below if the freeze wasn't available.
                if (action is AllInOneAction.Capture or AllInOneAction.Ocr)
                    captured = selector.TakeCapturedRegion();
            }
            finally
            {
                _cancelSelector = null;
                FastAllInOneSelectorDialog.Return(selector);
                if (measureRequested && _pendingCaptureCommand is null)
                {
                    // Park it in the pending slot rather than queueing it: QueueCaptureCommand
                    // would be dropped by the still-set _captureInProgress guard, and this is
                    // the slot FinishCaptureFlow drains the moment it clears that guard.
                    // Never over a command already parked there — the slot belongs to the
                    // drain, and QueueCaptureCommand guards it the same way.
                    _pendingCaptureCommand = "measure";
                }
                else if (measureRequested)
                {
                    // The slot is taken by a capture the user started with a hotkey while the
                    // bar was open, and it wins. Say so: this is the only button on that bar
                    // whose click can end with nothing opening, and silence reads as a crash.
                    Toast("Measure", "A capture is already running, so measure did not start. Press Ctrl+Shift+9 to try again.");
                }
            }

            // Timer waits too: the whole point is to photograph what the screen looks like
            // AFTER the delay, so the frozen crop is deliberately not used and the overlay
            // has to be gone before the countdown starts.
            if (action is AllInOneAction.Scroll or AllInOneAction.Timer ||
                (captured is null && action is AllInOneAction.Capture or AllInOneAction.Ocr))
            {
                await WaitForOverlayDismissAsync();
            }

            var physicalScreenRect = ToScreenRect(regionPx);
            if (action == AllInOneAction.Timer &&
                !await FastSelfTimerWindow.RunAsync(_settings.Current.SelfTimerSeconds, physicalScreenRect))
                return;

            if (action is AllInOneAction.Capture or AllInOneAction.Ocr or AllInOneAction.Timer)
            {
                captured ??= await CaptureSelectedRegionAsync(regionPx, $"all-in-one {action.ToString().ToLowerInvariant()}");
                captured = CaptureService.MaskWindowCapture(captured, selectedWindow, physicalScreenRect,
                    _settings.Current.TrimWindowShadow);
            }

            switch (action)
            {
                case AllInOneAction.Capture:
                case AllInOneAction.Timer:
                    await HandleCapture(captured!, originScreenRect: physicalScreenRect);
                    break;
                case AllInOneAction.Ocr:
                {
                    // The result toast comes up over the selection, on its own monitor.
                    SD.Rectangle where = physicalScreenRect;
                    var anchor = new SD.Point(where.X + where.Width / 2, where.Y + where.Height / 2);
                    using (captured) await RunOcrToClipboard(captured!, anchor);
                    break;
                }
                case AllInOneAction.Record:
                    Recording.ToggleFlowWithRegion(regionPx);
                    break;
                case AllInOneAction.Scroll:
                    var region = regionPx;
                    region.Offset(CaptureService.VirtualScreen.X, CaptureService.VirtualScreen.Y);
                    var (stitched, cancelled) = await ScrollingStatusWindow.Run(region);
                    if (stitched is not null)
                        await HandleCapture(stitched, historyKind: HistoryCaptureKind.Scrolling, originScreenRect: region);
                    else if (!cancelled)
                        ShowEmptyScrollToast(region);
                    break;
            }
        });

    /// <summary>Captures the virtual desktop, optionally hiding desktop icons first per settings.</summary>
    private SD.Bitmap CaptureDesktopRespectingSettings()
    {
        // The hidden test desktop cannot always supply screen pixels. Feed the
        // normal capture pipeline a fixture without reading the interactive desktop.
        if (_startup?.Isolated == true && Environment.GetEnvironmentVariable("WINSHOT_TEST_CAPTURE_FILE") is { } path)
        {
            using var source = new SD.Bitmap(path);
            return CaptureService.CloneBitmap(source);
        }
        return WithCursorIfWanted(
            DesktopIconCaptureGuard.Run(
                _settings.Current.HideDesktopIconsDuringCapture,
                () => DesktopIcons.Visible,
                DesktopIcons.Hide,
                DesktopIcons.Show,
                Thread.Sleep,
                CaptureService.CaptureVirtualDesktop),
            CaptureService.VirtualScreen);
    }

    private SD.Bitmap CaptureScreenRegionRespectingSettings(SD.Rectangle screenRect) =>
        WithCursorIfWanted(
            DesktopIconCaptureGuard.Run(
                _settings.Current.HideDesktopIconsDuringCapture,
                () => DesktopIcons.Visible,
                DesktopIcons.Hide,
                DesktopIcons.Show,
                Thread.Sleep,
                () => CaptureService.CaptureScreenRegion(screenRect)),
            screenRect);

    /// <summary>
    /// Draws the pointer into a live grab when the user asked for it. Only live grabs: the
    /// selector's frozen snapshot excludes its own overlay and never has a cursor in it, so
    /// there is nothing to honour on that path.
    /// </summary>
    private SD.Bitmap WithCursorIfWanted(SD.Bitmap capture, SD.Rectangle screenRect)
    {
        if (_settings.Current.CursorOnScreenshots)
            CursorOverlay.Draw(capture, screenRect);
        return capture;
    }

    /// <summary>A selector rect (virtual-screen relative) as real screen coordinates.</summary>
    private static SD.Rectangle ToScreenRect(SD.Rectangle virtualRegion)
    {
        var r = virtualRegion;
        r.Offset(CaptureService.VirtualScreen.X, CaptureService.VirtualScreen.Y);
        return r;
    }

    private async Task<SD.Bitmap> CaptureSelectedRegionAsync(SD.Rectangle virtualRegion, string metricName)
    {
        var screenRegion = ToScreenRect(virtualRegion);
        var sw = Stopwatch.StartNew();
        try
        {
            return await RunCaptureWorkAsync(() => CaptureScreenRegionRespectingSettings(screenRegion));
        }
        finally
        {
            LogPerf($"{metricName} screen grab", sw);
        }
    }

    private static Task WaitForOverlayDismissAsync() => Task.Delay(OverlayDismissDelayMs);

    private static Task<List<WindowInfo>> CreateWindowListTask() =>
        Task.FromResult(WindowEnumerator.GetTopLevelWindows());

    private static void TrackFirstRender(Window window, string metricName)
    {
        var sw = Stopwatch.StartNew();
        bool logged = false;
        EventHandler? handler = null;
        void LogOnce()
        {
            if (logged) return;
            logged = true;
            if (handler is not null)
                window.ContentRendered -= handler;
            LogPerf($"{metricName} first render", sw);
        }
        handler = (_, _) => LogOnce();
        window.ContentRendered += handler;
        window.Dispatcher.BeginInvoke(
            System.Windows.Threading.DispatcherPriority.ApplicationIdle,
            new Action(LogOnce));
    }

    private static void LogPerf(string metricName, Stopwatch sw) =>
        Log.Info($"Perf {metricName}: {sw.ElapsedMilliseconds} ms");

    private static void LogOverlayPerf(Stopwatch sw, long createMs, long wireMs, long showMs)
    {
        if (sw.ElapsedMilliseconds > 50)
            Log.Info($"Perf quick actions overlay breakdown: create={createMs} wire={wireMs} show={showMs} total={sw.ElapsedMilliseconds} ms");
    }

    private static Task<T> RunCaptureWorkAsync<T>(Func<T> work) =>
        Task.Factory.StartNew(
            work,
            CancellationToken.None,
            TaskCreationOptions.DenyChildAttach | TaskCreationOptions.LongRunning,
            TaskScheduler.Default);

    /// <summary>Every captured bitmap funnels through here: optional downscale, then the
    /// after-capture set (history included).</summary>
    /// <remarks>
    /// The two optional pixel passes (HiDPI downscale and the standing screenshot backdrop)
    /// run on a worker thread. A backdrop with a shadow over a 4K capture is a few hundred
    /// milliseconds of GDI+, and running it inline froze the UI thread between the selector
    /// closing and the card appearing, which read as capture lag and stalled any motion in
    /// flight. The window-capture backdrop already moved off-thread for the same reason.
    /// With both passes off (the defaults) nothing awaits, so the whole set still runs
    /// before this returns.
    /// </remarks>
    private async Task HandleCapture(
        SD.Bitmap bmp,
        string? postCaptureActionOverride = null,
        HistoryCaptureKind historyKind = HistoryCaptureKind.Regular,
        SD.Rectangle? originScreenRect = null,
        PostCaptureSet? actionsOverride = null)
    {
        // A winshot://…?then=copy,save URL overrides the after-capture set for this capture
        // only. Taken (and cleared) unconditionally, so an override that never reached a
        // capture — a cancelled selector — cannot leak into the next hotkey press.
        actionsOverride ??= TakeThenOverride();

        // The shutter, at the moment the pixels exist. Fire-and-forget: audio never
        // delays the capture or the surface that follows it.
        CaptureSound.Play(_settings.Current);

        Settings current = _settings.Current;
        bool downscale = current.DownscaleHiDpi &&
            HiDpiDownscale.TryGetTargetSize(bmp.Width, bmp.Height, SystemDpiScale, out _, out _);
        // AppliesTo, not IsEnabled: the "Capture window with background" override is on its
        // way to the interactive composer, which frames the shot itself.
        bool backdrop = ScreenshotBackdrop.AppliesTo(current.ScreenshotBackground, postCaptureActionOverride);
        if (downscale || backdrop)
        {
            SD.Bitmap source = bmp;
            double dpiScale = SystemDpiScale;
            string? mode = current.ScreenshotBackground;
            string? color = current.ScreenshotBackgroundColor;
            bool shadow = current.ScreenshotBackgroundShadow;
            bmp = await RunCaptureWorkAsync(() => PrepareCapturePixels(source, downscale, dpiScale, backdrop, mode, color, shadow));
        }

        // "Add background" has no matrix cell — it only ever arrives as a per-invocation
        // override (the tray's "Capture window with background").
        if (postCaptureActionOverride == PostCaptureAction.Background)
        {
            _ = AddHistoryAsync(bmp, cloneOnCallerThread: true, historyKind);
            try
            {
                var composer = new BackgroundComposerWindow(bmp, _settings, _history);
                TrackFirstRender(composer, "background window");
                composer.Show();
            }
            catch { bmp.Dispose(); throw; }
            return;
        }

        PostCaptureSet actions = actionsOverride
            ?? (postCaptureActionOverride is not null
                ? PostCaptureSet.Single(postCaptureActionOverride, alsoCopy: _settings.Current.ScreenshotCopy)
                : PostCaptureSet.ForScreenshot(_settings.Current));

        // Every box unticked would mean a capture that vanishes with no trace on screen.
        // Show the card instead — history still has it, and the user can see what happened.
        if (actions.IsEmpty)
            actions = actions with { Overlay = true };

        RunPostCaptureSet(bmp, actions, historyKind, originScreenRect);
    }

    /// <summary>The optional pixel passes, in order: downscale first, so the backdrop's
    /// padding is measured against the pixels that ship. Runs on a worker thread and owns
    /// <paramref name="bmp"/>; a pass that fails leaves the previous pixels in place.</summary>
    private static SD.Bitmap PrepareCapturePixels(
        SD.Bitmap bmp, bool downscale, double dpiScale,
        bool backdrop, string? mode, string? color, bool shadow)
    {
        if (downscale && HiDpiDownscale.TryGetTargetSize(bmp.Width, bmp.Height, dpiScale, out int w, out int h))
        {
            try
            {
                var scaled = BitmapEffects.Resize(bmp, w, h);
                bmp.Dispose();
                bmp = scaled;
            }
            catch (Exception ex) { Log.Error("HiDPI downscale failed", ex); }
        }

        // None does nothing, and a backdrop that fails to compose returns null rather than
        // a capture.
        if (backdrop && ScreenshotBackdrop.Compose(bmp, mode, color, shadow) is SD.Bitmap framed)
        {
            bmp.Dispose();
            bmp = framed;
        }
        return bmp;
    }

    /// <summary>
    /// Runs the after-capture <b>set</b>. Order is fixed: history, then the disk write, then
    /// the windows that stay open, then the clipboard, and the Quick Access card last so it
    /// lands on top. Each consumer holds its own clone, so the clipboard write landing after
    /// two windows opened costs nothing.
    /// </summary>
    /// <remarks>
    /// One consumer owns the original bitmap and the deferred history + auto-copy work that
    /// hangs off it — the Quick Access card when it is on, otherwise the annotation editor.
    /// Every other consumer gets its own clone taken on THIS thread: a background clone races
    /// the new owner's LockBits/Dispose on a single-accessor GDI+ bitmap, and a set can hand
    /// the same capture to four owners at once.
    /// </remarks>
    private void RunPostCaptureSet(
        SD.Bitmap bmp,
        PostCaptureSet actions,
        HistoryCaptureKind historyKind,
        SD.Rectangle? originScreenRect = null)
    {
        var png = actions.Save && _settings.Current.HistoryEnabled ? new ImageSaver.SharedPng() : null;
        bool cardOwns = actions.Overlay;
        bool editorOwns = !cardOwns && actions.Annotate;
        bool ownerRunsHistoryAndCopy = cardOwns || editorOwns;

        try
        {
            if (!ownerRunsHistoryAndCopy)
                _ = AddHistoryAsync(bmp, cloneOnCallerThread: true, historyKind, png);

            // PostCaptureSet's field order IS this order, and its remarks say why: the sinks
            // that finish and let go of their copy first, then the windows that stay open,
            // then the card on top. Copy leads because it is the one the user can lose — with
            // "Ask for a name" on, Save opens a modal, and a clipboard write queued behind
            // that modal does not happen until the user answers it.
            if (actions.Copy && !ownerRunsHistoryAndCopy)
            {
                _ = CopyToClipboardAndNotifyAsync(
                    CaptureService.CloneBitmap(bmp),
                    takeOwnership: true,
                    showSuccess: true,
                    showFailure: true,
                    includePng: true,
                    failureContext: "Copy failed");
            }

            if (actions.Save)
                SaveSilently(CaptureService.CloneBitmap(bmp), png); // takes ownership

            if (actions.Annotate && !editorOwns)
                OpenDirectEditCapture(CaptureService.CloneBitmap(bmp), historyKind,
                    addHistory: false, autoCopy: false, originScreenRect: originScreenRect);

            if (actions.Pin)
            {
                // The clone is the pin's the moment the constructor takes it; the outer catch
                // only knows about the original, so a pin window that fails to CONSTRUCT must
                // free it. Past the constructor the window owns it — freeing it there would
                // leave a live window painting from a disposed bitmap.
                SD.Bitmap forPin = CaptureService.CloneBitmap(bmp);
                FastPinWindow pin;
                try { pin = new FastPinWindow(forPin, _settings); }
                catch { forPin.Dispose(); throw; }
                PerfLog.TrackFirstShown(pin, "pin window");
                pin.Show();
            }

            if (cardOwns)
            {
                ShowOverlayWithDeferredCaptureWork(bmp, autoCopy: actions.Copy, historyKind,
                    originScreenRect is { } rect ? WF.Screen.FromRectangle(rect).WorkingArea : null, png);
                return;
            }

            if (editorOwns)
            {
                OpenDirectEditCapture(bmp, historyKind,
                    addHistory: true, autoCopy: actions.Copy, originScreenRect: originScreenRect, png: png);
                return;
            }
        }
        catch
        {
            bmp.Dispose();
            throw;
        }

        // No owner took the original (copy/save/pin already hold their own clones).
        bmp.Dispose();
    }

    /// <param name="addHistory">False when another consumer in the same after-capture set
    /// already owns the single history add.</param>
    private void OpenDirectEditCapture(
        SD.Bitmap bmp,
        HistoryCaptureKind historyKind,
        bool addHistory = true,
        bool autoCopy = true,
        SD.Rectangle? originScreenRect = null,
        ImageSaver.SharedPng? png = null)
    {
        DirectEditCaptureTestHooks? hooks = DirectEditTestHooks;
        // Read the tag NOW, on the caller's thread. The field is overwritten by the next
        // QueueCaptureCommand and this write runs later on the thread pool, so a second hotkey
        // press straight after a capture used to stamp capture B's "@app" onto capture A's file.
        string? sourceApp = _captureSourceApp;
        Func<SD.Bitmap, Task> historyWork = addHistory
            ? hooks?.HistoryWork ?? (source =>
                Task.Run(() =>
                {
                    try { _history.AddShared(source, historyKind, sourceApp, png); }
                    catch (Exception ex) { Log.Error("Failed to add direct Edit capture to history", ex); }
                }))
            : _ => Task.CompletedTask;
        Func<SD.Bitmap, Task>? autoCopyWork = autoCopy
            ? hooks?.AutoCopyWork ?? CopyBorrowedCaptureToClipboardAsync
            : null;
        var handoff = new DirectEditCaptureHandoff(bmp, historyWork, autoCopyWork);

        // This method owns the bitmap it is handed, so the guard lives here: it is the only
        // one that also covers the CLONE the "annotate alongside the card" branch passes,
        // which RunPostCaptureSet's own catch knows nothing about.
        try
        {
            var win = EditorWindow.CreateForDirectCapture(bmp, _settings, _history, handoff.RunAsync);
            // After-capture = Edit has an origin rect just like the quick-actions card does;
            // without this the editor opened centred on the PRIMARY, so a shot taken on a
            // second monitor left the display the user was looking at.
            if (originScreenRect is SD.Rectangle origin) win.GrowFrom(origin);
            WireEditorCopyToQuickAccess(win, originatingOverlay: null);
            hooks?.ConfigureEditor?.Invoke(win);
            TrackFirstRender(win, "editor window");
            win.Show();
            hooks?.EditorShown?.Invoke(win);
        }
        catch
        {
            bmp.Dispose();
            throw;
        }
    }

    internal void HandleCaptureForTest(
        SD.Bitmap bmp,
        string? postCaptureActionOverride = null,
        HistoryCaptureKind historyKind = HistoryCaptureKind.Regular,
        SD.Rectangle? originScreenRect = null,
        PostCaptureSet? actionsOverride = null)
    {
        // With the optional pixel passes off this finishes synchronously; surface its fault.
        Task handled = HandleCapture(bmp, postCaptureActionOverride, historyKind, originScreenRect, actionsOverride);
        if (handled.IsCompleted)
            handled.GetAwaiter().GetResult();
    }

    internal void SetHistoryForTest(HistoryService history) => _history = history;

    private Task<string?> AddHistoryAsync(
        SD.Bitmap bmp,
        bool cloneOnCallerThread,
        HistoryCaptureKind historyKind = HistoryCaptureKind.Regular,
        ImageSaver.SharedPng? png = null)
    {
        if (cloneOnCallerThread)
        {
            try
            {
                return AddHistoryCopyAsync(CaptureService.CloneBitmap(bmp), historyKind, png);
            }
            catch (Exception ex)
            {
                Log.Error("Failed to clone capture for history", ex);
                return Task.FromResult<string?>(null);
            }
        }

        string? sourceApp = _captureSourceApp;
        return TrackWorkerJob(Task.Run(() =>
        {
            try
            {
                using var copy = CaptureService.CloneBitmap(bmp);
                return _history.AddShared(copy, historyKind, sourceApp, png);
            }
            catch (Exception ex)
            {
                Log.Error("Failed to add capture to history", ex);
                return null;
            }
        }));
    }

    private Task<string?> AddHistoryCopyAsync(
        SD.Bitmap copy,
        HistoryCaptureKind historyKind = HistoryCaptureKind.Regular,
        ImageSaver.SharedPng? png = null)
    {
        string? sourceApp = _captureSourceApp;
        return TrackWorkerJob(Task.Run(() =>
        {
            using (copy)
            {
                try { return _history.AddShared(copy, historyKind, sourceApp, png); }
                catch (Exception ex)
                {
                    Log.Error("Failed to add capture to history", ex);
                    return null;
                }
            }
        }));
    }

    private RecordingController Recording
    {
        get
        {
            if (_recording is not null)
                return _recording;
            // The controller can launch either recording editor directly.
            ThemeResources.EnsureLoaded();
            _recording = new RecordingController(_settings, _history);
            _recording.RecordingElapsedChanged += OnRecordingElapsedChanged;
            _recording.RecordingActiveChanged += OnRecordingActiveChanged;
            return _recording;
        }
    }

    /// <summary>Swaps the tray icon to a stop glyph for the length of the take, so the tray
    /// says a recording is live and one click on it ends the recording.</summary>
    private void OnRecordingActiveChanged(bool recording)
    {
        // A take releases the duplication device (the recorder needs the outputs); build it
        // again once the take is over, so the next screenshot still opens frozen.
        if (!recording)
        {
            _recordingElapsed = null;
            RewarmFreezeSourceSoon();
        }
        if (_tray is null)
            return;
        _tray.Icon = recording ? TrayIconFactory.CreateRecording() : TrayIconFactory.Create();
        if (!recording)
            _tray.Text = "WinShot";
        if (_tray.ContextMenuStrip is { } menu && !menu.IsDisposed)
            RefreshTrayRecordingRows(menu);
    }

    private void OnRecordingElapsedChanged(TimeSpan? elapsed)
    {
        _recordingElapsed = elapsed;
        if (_tray is null)
            return;
        _tray.Text = elapsed is null
            ? "WinShot"
            : $"WinShot — Recording {(int)elapsed.Value.TotalMinutes:00}:{elapsed.Value.Seconds:00}";
        if (_recordingStatusMenuItem is not null && !_recordingStatusMenuItem.IsDisposed && elapsed is TimeSpan t)
            _recordingStatusMenuItem.Text = $"Status: Recording {(int)t.TotalMinutes:00}:{t.Seconds:00}";
    }

    private Task QueueAutoClipboardCopy(SD.Bitmap bmp, bool takeOwnership = false)
    {
        if (Environment.TickCount64 < Interlocked.Read(ref _autoCopySuppressedUntilTick))
        {
            if (takeOwnership)
                bmp.Dispose();
            Log.Info("Auto-copy to clipboard skipped: clipboard temporarily unavailable.");
            return Task.CompletedTask;
        }

        return CopyToClipboardAndNotifyAsync(
            bmp,
            takeOwnership: takeOwnership,
            showSuccess: false,
            showFailure: false,
            includePng: false,
            failureContext: "Auto-copy to clipboard skipped",
            isAutoCopy: true);
    }

    private async Task CopyBorrowedCaptureToClipboardAsync(SD.Bitmap bmp)
    {
        if (Environment.TickCount64 < Interlocked.Read(ref _autoCopySuppressedUntilTick))
        {
            Log.Info("Auto-copy to clipboard skipped: clipboard temporarily unavailable.");
            return;
        }

        try
        {
            await CaptureService.CopyToClipboardBorrowedAsync(bmp, includePng: false);
        }
        catch (Exception ex)
        {
            Interlocked.Exchange(
                ref _autoCopySuppressedUntilTick,
                Environment.TickCount64 + AutoCopyFailureCooldownMs);
            Log.Info($"Auto-copy to clipboard skipped: {ex.Message}");
        }
    }

    private async Task CopyToClipboardAndNotifyAsync(
        SD.Bitmap bmp,
        bool takeOwnership,
        bool showSuccess,
        bool showFailure,
        bool includePng,
        string failureContext,
        bool isAutoCopy = false)
    {
        try
        {
            await CaptureService.CopyToClipboardAsync(bmp, takeOwnership, includePng);
            // No "Copied" toast on success: Isaiah asked for it gone (2026-11-03). A failed
            // copy still says so below.
            _ = showSuccess;
        }
        catch (Exception ex)
        {
            if (showFailure)
            {
                Log.Error(failureContext, ex);
                await Dispatcher.InvokeAsync(() => ShowBalloon("Copy failed", FriendlyError.For(ex), ToastSeverity.Error));
            }
            else
            {
                if (isAutoCopy)
                    Interlocked.Exchange(
                        ref _autoCopySuppressedUntilTick,
                        Environment.TickCount64 + AutoCopyFailureCooldownMs);
                Log.Info($"{failureContext}: {ex.Message}");
            }
        }
    }

    private void ShowOverlayWithDeferredCaptureWork(
        SD.Bitmap bmp,
        bool autoCopy,
        HistoryCaptureKind historyKind,
        SD.Rectangle? targetWorkingArea,
        ImageSaver.SharedPng? png = null)
    {
        var sw = Stopwatch.StartNew();
        var historyPathSource = new TaskCompletionSource<string?>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var captureWorkComplete = new TaskCompletionSource<object?>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        var overlay = FastQuickActionsWindow.CreateWithDeferredImageRelease(
            bmp,
            _settings,
            historyPathSource.Task,
            captureWorkComplete.Task,
            targetWorkingArea);
        long createMs = sw.ElapsedMilliseconds;
        WireOverlay(overlay);
        long wireMs = sw.ElapsedMilliseconds - createMs;
        // Start before returning to the input pump. A target can request HDROP on
        // DragEnter, and that synchronous OLE call must never wait on a UI callback.
        _ = TrackWorkerJob(RunDeferredOverlayCaptureWorkAsync(bmp, historyPathSource, captureWorkComplete, autoCopy, historyKind, png));
        long queueMs = sw.ElapsedMilliseconds - createMs - wireMs;
        overlay.Show();
        long totalMs = sw.ElapsedMilliseconds;
        long showMs = totalMs - createMs - wireMs - queueMs;
        Log.Info($"Perf quick actions overlay breakdown: create={createMs} wire={wireMs} show={showMs} total={totalMs} ms (background work queued in {queueMs} ms)");
    }

    private async Task RunDeferredOverlayCaptureWorkAsync(
        SD.Bitmap bmp,
        TaskCompletionSource<string?> historyPathCompletion,
        TaskCompletionSource<object?> captureWorkCompletion,
        bool autoCopy,
        HistoryCaptureKind historyKind,
        ImageSaver.SharedPng? png = null)
    {
        try
        {
            // The clipboard first and alongside history, never behind it. History encodes a
            // PNG and writes it to disk, which on a large capture is hundreds of ms, and the
            // copy used to wait for all of it: select, press Ctrl+V straight away, and the
            // OLD clipboard pasted. Both clone under CloneBitmap's lock on bmp, so running
            // them together is safe.
            Task copy = autoCopy ? QueueAutoClipboardCopy(bmp) : Task.CompletedTask;
            string? sourceApp = _captureSourceApp;
            string? historyPath = !_settings.Current.HistoryEnabled ? null : await Task.Run(() =>
            {
                try
                {
                    using var copy = CaptureService.CloneBitmap(bmp);
                    return _history.AddFast(copy, historyKind, sourceApp, png);
                }
                catch (Exception ex)
                {
                    Log.Error("Failed to add capture to history", ex);
                    return null;
                }
            }).ConfigureAwait(false);
            historyPathCompletion.TrySetResult(historyPath);

            // Await the copy: captureWorkCompletion is the overlay's gate for disposing
            // bmp, and the copy's clone happens on its own STA thread — completing the
            // gate with the copy still in flight let a quickly-dismissed overlay dispose
            // bmp under the clone (auto-copy silently died + armed the 8s suppression).
            await copy.ConfigureAwait(false);

            captureWorkCompletion.TrySetResult(null);
        }
        catch (Exception ex)
        {
            Log.Error("Deferred overlay capture work failed", ex);
            historyPathCompletion.TrySetResult(null);
        }
        finally
        {
            captureWorkCompletion.TrySetResult(null);
            MemoryCleanup.Request();
        }
    }

    private void ShowOverlay(SD.Bitmap bmp, string? historyPath)
    {
        var sw = Stopwatch.StartNew();
        var overlay = new FastQuickActionsWindow(bmp, _settings, historyPath);
        long createMs = sw.ElapsedMilliseconds;
        PerfLog.TrackFirstShown(overlay, "quick actions overlay");
        WireOverlay(overlay);
        long wireMs = sw.ElapsedMilliseconds - createMs;
        overlay.Show();
        long showMs = sw.ElapsedMilliseconds - createMs - wireMs;
        LogOverlayPerf(sw, createMs, wireMs, showMs);
    }

    private void WireOverlay(FastQuickActionsWindow overlay)
    {
        overlay.EditRequested += OpenEditorFromOverlay;
        overlay.PinRequested += PinFromOverlay;
        overlay.OcrRequested += OcrFromOverlay;
        overlay.BackgroundRequested += BackgroundFromOverlay;
    }

    private void SaveSilently(SD.Bitmap bmp, ImageSaver.SharedPng? png)
    {
        string path;
        try
        {
            Directory.CreateDirectory(_settings.Current.SaveFolder);
            path = FileNamer.NextUniquePath(
                _settings,
                _settings.Current.SaveFolder,
                ImageFormatChooser.Resolve(_settings.Current.ImageFormat, bmp));
        }
        catch (Exception ex)
        {
            bmp.Dispose();
            Log.Error("Could not choose a save path", ex);
            ShowBalloon("Save failed", FriendlyError.For(ex), ToastSeverity.Error);
            return;
        }

        if (_settings.Current.AskForNameAfterCapture)
        {
            // The resolved template is the default, so the prompt costs one Enter for
            // anyone who only wanted the option available.
            string suggested = Path.GetFileNameWithoutExtension(path);
            string? answer;
            try
            {
                answer = ThemedInputDialog.Ask(
                    null,
                    "Name this capture",
                    $"Saving into {_settings.Current.SaveFolder}",
                    suggested);
            }
            catch (Exception ex)
            {
                // This runs inside the after-capture set. Letting a dialog failure escape kills
                // every action queued behind it — the pin and the card never open — and the user
                // gets one generic "Capture failed". Fall back to the resolved name instead.
                Log.Error("The name prompt could not be shown; saving under the default name", ex);
                answer = suggested;
            }
            if (answer is null)
            {
                // Cancelling a name prompt is a decision, not a failure — but it is still a
                // decision the user has to see landing, or the app just goes quiet on them.
                bmp.Dispose();
                Log.Info("Save cancelled at the name prompt");
                NotifyAction(NotifiedAction.Save, "Save cancelled",
                    "The capture is still in History.", severity: ToastSeverity.Info);
                return;
            }
            string chosen = ThemedInputDialog.SanitizeFileName(answer, suggested);
            if (!string.Equals(chosen, suggested, StringComparison.Ordinal))
            {
                try
                {
                    path = FileNamer.UniquePathFor(
                        _settings.Current.SaveFolder, chosen, Path.GetExtension(path));
                }
                catch (Exception ex)
                {
                    bmp.Dispose();
                    Log.Error("Could not use the name you entered", ex);
                    ShowBalloon("Save failed", FriendlyError.For(ex), ToastSeverity.Error);
                    return;
                }
            }
        }

        _ = TrackWorkerJob(Task.Run(() =>
        {
            using (bmp)
            {
                try
                {
                    ImageSaver.Save(bmp, path, png);
                    Dispatcher.InvokeAsync(() =>
                    {
                        NotifyAction(
                            NotifiedAction.Save, "Saved", Path.GetFileName(path), trayBeat: true);
                    });
                }
                catch (Exception ex)
                {
                    Log.Error("Silent save failed", ex);
                    Dispatcher.InvokeAsync(() => ShowBalloon("Save failed", FriendlyError.For(ex), ToastSeverity.Error));
                }
            }
        }));
    }

    // ---- Feature entry points ----

    // Toggling a recording is legal while one is running (that's the stop path), but a
    // screenshot selector being open means its overlay would bury/battle the record UI.
    private void RecordFlow()
    {
        if (_captureInProgress) return;
        Recording.ToggleFlow();
    }

    private void RecordDisplayFlow()
    {
        if (_captureInProgress) return;
        Recording.ToggleDisplayFlow();
    }

    private void OcrFlow() => RunCaptureFlow(
        "OCR capture failed", "OCR failed", async () =>
        {
            OcrService.Warm();
            SD.Bitmap? crop = null;
            SD.Point? anchor = null;
            var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
            selector.InitialFrame = _activeFrame;
            _cancelSelector = selector.Cancel;
            PerfLog.TrackFirstShown(selector, "ocr selector");
            try
            {
                // The same selector as Capture region, element and window hover included, so
                // a click reads the paragraph, panel or window under the pointer. It used to
                // open a bare drag-only selector: nothing lit up under the pointer, a click
                // did nothing, and it felt like a different tool.
                if (await selector.ShowAsync(FastRegionSelectorDialog.SelectorMode.Area, elementHover: true) == WF.DialogResult.OK &&
                    selector.SelectedRegionPx is SD.Rectangle region)
                {
                    // Screen center of the selection, so the confirmation HUD pops over it.
                    var vs = CaptureService.VirtualScreen;
                    anchor = new SD.Point(vs.X + region.X + region.Width / 2, vs.Y + region.Y + region.Height / 2);
                    // Prefer the frozen-snapshot crop; fall back to a live grab.
                    crop = selector.TakeCapturedRegion();
                    if (crop is null)
                    {
                        await WaitForOverlayDismissAsync();
                        crop = await CaptureSelectedRegionAsync(region, "ocr");
                    }
                    crop = MaskSelectedWindow(selector, region, crop);
                }
            }
            finally
            {
                _cancelSelector = null;
                FastRegionSelectorDialog.Return(selector);
            }
            if (crop is null) return;
            using (crop)
                await RunOcrToClipboard(crop, anchor);
        });

    private async Task RunOcrToClipboard(
        SD.Bitmap bmp,
        SD.Point? anchor = null,
        FastQuickActionsWindow? card = null)
    {
        OcrCaptureResult result;
        ToastWindow? working = null;
        try
        {
            var sw = Stopwatch.StartNew();
            // OcrUnavailableException is the one exception in this flow whose message is
            // written for the user, so it is the one allowed on screen verbatim. Catching
            // InvalidOperationException instead caught the type and not the message: any
            // framework InvalidOperationException from the SoftwareBitmap/GDI+ work inside
            // ExtractAsync reached the user as raw exception text.
            Task<OcrCaptureResult> extraction = OcrService.ExtractAsync(bmp, _settings.Current.OcrJoinLines);

            // The selector is already gone and the result toast is not up yet, so a slow read
            // used to happen against a completely unchanged screen. Only a read the user
            // would actually notice is announced: a warm engine on a small crop finishes
            // inside the delay and says nothing at all.
            if (await Task.WhenAny(extraction, Task.Delay(WorkingIndicatorDelayMs)) != extraction)
            {
                // Sticky, not holdLong: a read slow enough to have earned an indicator can
                // outlive 4.5 s (a cold engine on a big crop), and counting down would put
                // the screen back to saying nothing with the work still in flight. Every
                // exit below either closes this toast or replaces it with the result.
                working = ShowOcrToast("Reading text", "Working on the selection.",
                    anchor ?? CardAnchor(card), onOpen: null, ToastSeverity.Info,
                    extras: new ToastExtras { Sticky = true });
            }

            result = await extraction;
            LogPerf("ocr extract", sw);
        }
        catch (OcrUnavailableException ex)
        {
            Log.Info($"OCR unavailable: {ex.Message}");
            ShowBalloon("OCR unavailable", ex.Message, ToastSeverity.Error);
            return;
        }

        try
        {
            OcrClipboardPayload? payload = OcrClipboardFormatter.Build(result);
            if (payload is null)
            {
                if (card is not null)
                {
                    // The card's status flash is the feedback here, so nothing replaces the
                    // working toast; close it rather than leave it dwelling over the answer.
                    CloseWorkingToast(working);
                    card.FlashStatus("No text found");
                }
                // A toast result replaces the working one; a null return means the toast could
                // not be built and the shell balloon answered instead, so nothing replaced it
                // and it would dwell for its full 30 s backstop over an answer already given.
                else if (ShowOcrToast(
                             "Nothing found", "No text or codes in the selection.", anchor,
                             onOpen: null, ToastSeverity.Info, holdLong: true) is null)
                    CloseWorkingToast(working);
                return;
            }

            await CaptureService.SetTextToClipboardAsync(payload.ClipboardText);
            Action? open = BuildOpenAction(payload.ClipboardText);
            if (card is not null && open is null)
            {
                // "Text copied" was hard-coded here, so a QR code run from the card was
                // announced as text. The formatter already knows which it was.
                CloseWorkingToast(working);
                card.FlashStatus(payload.BalloonTitle);
            }
            else
            {
                // A decoded link is a decision, not a confirmation: the card's status flash
                // has nowhere to put an Open button, so the toast comes up over the card.
                if (ShowOcrToast(payload.BalloonTitle, payload.Preview,
                        anchor ?? CardAnchor(card), open,
                        extras: open is not null ? LinkExtras() : LineBreakExtras(result)) is null)
                    CloseWorkingToast(working);
            }
        }
        catch (ExternalException ex)
        {
            // ExternalException, not COMException: SetTextToClipboardAsync gives up with a
            // BARE ExternalException (CaptureService's own comment says why), and COMException
            // derives FROM it — so the narrower catch missed the one failure it was written
            // for and the user was told "OCR failed" for a busy clipboard.
            Log.Info($"OCR clipboard copy skipped: {ex.Message}");
            // One condition reads one way across surfaces: this used to name the state
            // ("the clipboard is busy") without saying what to do about it, while every
            // other copy path said to try again in a moment.
            CloseWorkingToast(working);
            ShowBalloon("Copy failed", FriendlyError.For(ex), ToastSeverity.Error);
        }
    }

    /// <summary>How long a read has to run before it is worth telling the user it is
    /// running. Under this, the result lands before an indicator could be read.</summary>
    private const int WorkingIndicatorDelayMs = 220;

    /// <summary>Takes the working state down when the result is not itself a toast (the card
    /// paths). A toast result replaces it on its own -- that is what showing one does.</summary>
    private static void CloseWorkingToast(ToastWindow? working)
    {
        if (working is null || working.IsDisposed) return;
        try { working.Close(); }
        catch (Exception ex) { Log.Error("Could not close the OCR working toast (non-fatal)", ex); }
    }

    /// <summary>
    /// Opening a link is a decision, so the toast waits for one: an explicit Don't open
    /// beside Open link, and a checkbox that stops the offer for good. It used to be a 4.5 s
    /// window with no way to decline and no way to say "stop asking".
    ///
    /// Declared deviation from §4.6, whose Fix column names the decline button "Dismiss":
    /// against a primary reading "Open link", "Don't open" says what declining does instead of
    /// naming the gesture, which is the sentence-case, consequence-phrased copy the rubric asks
    /// for. The behaviour the Fix column specifies -- a real second answer, not just a timeout
    /// -- is unchanged.
    /// </summary>
    private ToastExtras LinkExtras() => new()
    {
        Sticky = true,
        SecondaryText = "Don't open",
        CheckboxText = "Don't detect links",
        CheckboxChanged = dontDetect =>
        {
            _settings.Current.OcrDetectLinks = !dontDetect;
            // Quietly: Save() raises Changed, which unregisters and re-registers all eleven
            // global hotkeys. A tick on a toast checkbox must not risk "Some hotkeys
            // unavailable" because another app grabbed a gesture in the gap, and nothing
            // subscribes to OcrDetectLinks anyway.
            _settings.SaveQuietly();
        },
    };

    /// <summary>
    /// Line joining is a preference you can only judge after seeing the text, so the toast
    /// offers the other answer in place and re-copies. The formatter is pure and takes the
    /// flag as an argument, so this is the same call with it flipped.
    /// </summary>
    private ToastExtras? LineBreakExtras(OcrCaptureResult result)
    {
        // Nothing to join: one line either way, and a button that does nothing is worse
        // than no button.
        if (result.Lines.Count < 2) return null;

        bool joined = _settings.Current.OcrJoinLines;
        return new ToastExtras
        {
            ToggleText = joined ? "Add breaks" : "Cut breaks",
            Toggle = async () =>
            {
                joined = !joined;
                // Awaited, and through the same Combine the original copy used: a discarded
                // Task hid a busy clipboard behind a button that relabelled itself anyway,
                // and reformatting the text alone dropped any decoded code from underneath it.
                string text = OcrClipboardFormatter.Combine(
                    OcrTextFormatter.Format(result.Lines, joined), result.QrCodes);
                await CaptureService.SetTextToClipboardAsync(text);
                return joined ? "Add breaks" : "Cut breaks";
            },
        };
    }

    /// <summary>
    /// The top edge of the quick-actions card, so a toast raised from the card path lands
    /// over the capture it is about instead of in the tray corner. The card's midpoint would
    /// be wrong: ToastWindow places an anchored toast with its *bottom* just above the anchor,
    /// so anchoring to the centre parks a TopMost window across the card's upper band -- and a
    /// sticky link toast would sit there until clicked, hiding the thumbnail and swallowing
    /// the first click aimed at Copy or Edit. That is the overlap
    /// <see cref="ToastWindow.CornerPlacement"/> exists to prevent.
    /// </summary>
    private static SD.Point? CardAnchor(FastQuickActionsWindow? card)
    {
        if (card is null || card.IsDisposed) return null;
        SD.Rectangle bounds = card.Bounds;
        return new SD.Point(bounds.Left + (bounds.Width / 2), bounds.Top);
    }

    /// <summary>Returns an Open action when the copied text is a single http(s) URL
    /// (e.g. a decoded QR code) and the user still wants links detected, else null.</summary>
    private Action? BuildOpenAction(string? clipboardText)
    {
        if (OcrLink.Detect(clipboardText, _settings.Current.OcrDetectLinks) is not Uri uri)
            return null;
        return () => Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
    }

    /// <summary>Severity is per-call: "Nothing found" is not a success, and a checkmark on it
    /// reads as "it worked".</summary>
    private ToastWindow? ShowOcrToast(
        string title, string preview, SD.Point? anchor, Action? onOpen,
        ToastSeverity severity = ToastSeverity.Success, bool holdLong = false,
        ToastExtras? extras = null) =>
        NotifyAction(NotifiedAction.Ocr, title, preview, anchor, onOpen, severity, holdLong, extras: extras);

    private void ScrollingFlow(ScrollDirection? direction = null, bool reverse = false) => RunCaptureFlow(
        "Scrolling capture failed", "Scrolling capture failed", async () =>
        {
            SD.Rectangle? picked = null;
            SD.Point? panePress = null;
            var selector = FastRegionSelectorDialog.Rent(CreateWindowListTask, _settings);
            selector.InitialFrame = _activeFrame;
            _cancelSelector = selector.Cancel;
            PerfLog.TrackFirstShown(selector, "scrolling selector");
            try
            {
                if (await selector.ShowAsync(paneHover: true,
                        instruction: reverse
                            ? "Click a pane or drag an area, then scroll up"
                            : "Click a scrolling pane or drag an area") == WF.DialogResult.OK &&
                    selector.SelectedRegionPx is SD.Rectangle r)
                {
                    picked = r;
                    panePress = selector.PanePress;
                }
            }
            finally
            {
                _cancelSelector = null;
                FastRegionSelectorDialog.Return(selector);
            }
            if (picked is not SD.Rectangle region) return;

            await WaitForOverlayDismissAsync();
            region.Offset(CaptureService.VirtualScreen.X, CaptureService.VirtualScreen.Y);

            // Pane scoping runs ONLY for pane clicks: the highlighted-pane rect is a hint,
            // so the wheel probe verifies and tightens it. A hand-drawn marquee is an
            // explicit instruction — captured exactly as drawn, no second-guessing.
            SD.Rectangle refined = region;
            if (panePress is not null)
            {
                refined = await Task.Run(() =>
                {
                    var target = ScrollProbe.ProbePoint(region, panePress);
                    PaneInfo? hint = ScrollPaneDetector.FromPoint(target, TimeSpan.FromMilliseconds(700));
                    return ScrollProbe.Refine(region, hint, pointer: target);
                });
            }

            // Escape and Cancel are the user finishing the flow the way they chose to; only a
            // run that came back with nothing to show for it is a failure worth a red card.
            var (stitched, cancelled) = await ScrollingStatusWindow.Run(refined, direction, paneScoped: panePress is not null, reverse: reverse);
            if (stitched is not null)
                await HandleCapture(stitched, historyKind: HistoryCaptureKind.Scrolling, originScreenRect: refined);
            else if (!cancelled)
                ShowEmptyScrollToast(refined);
        });

    private void ShowEmptyScrollToast(SD.Rectangle region) =>
        ShowToast("Scrolling capture", "Nothing captured.",
            new SD.Point(region.X + region.Width / 2, region.Y + region.Height / 2), null, ToastSeverity.Error);

    private async void RestoreLastFlow()
    {
        string? path = FastQuickActionsWindow.PopRecentlyClosed();
        if (path is null)
        {
            // Prerequisite not met, not a failure — see CapturePreviousFlow.
            ShowBalloon("Restore", "No recently closed capture to restore.", ToastSeverity.Info, holdLong: true);
            return;
        }
        if (await LoadBitmapCopyAsync(path) is SD.Bitmap bmp)
            ShowOverlay(bmp, path);
    }

    private void OpenHistory()
    {
        var sw = Stopwatch.StartNew();
        var win = HistoryWindow.Show(_history, _settings);
        LogPerf("history window show", sw);
        win.EditRequested -= EditFromHistory;
        win.EditRequested += EditFromHistory;
        win.PinRequested -= PinFromHistory;
        win.PinRequested += PinFromHistory;
        win.RestoreRequested -= RestoreFromHistory;
        win.RestoreRequested += RestoreFromHistory;
        win.MultiPinRequested -= PinMultipleFromHistory;
        win.MultiPinRequested += PinMultipleFromHistory;
        win.NewCaptureRequested -= NewCaptureFromHistory;
        win.NewCaptureRequested += NewCaptureFromHistory;
    }

    /// <summary>
    /// The empty grid's "New capture" button. The region selector freezes the screen as it is and
    /// History is a 1200x760 window in the middle of it, so History has to be out of the frame or
    /// the primary call to action captures the window it lives in. The grid is empty by definition
    /// while that button is reachable, so there is nothing on screen worth keeping.
    /// </summary>
    private async void NewCaptureFromHistory(HistoryWindow win)
    {
        win.HideForCapture();
        // Let the compositor actually take the window off screen before the selector freezes it.
        await WaitForOverlayDismissAsync();
        if (QueueCaptureCommand("capture-area"))
            _afterCaptureFlow = win.ShowAfterCapture;
        else
            win.ShowAfterCapture();
    }

    private void OpenSettings()
    {
        var sw = Stopwatch.StartNew();
        SettingsWindow.Show(_settings);
        LogPerf("settings window show", sw);
    }

    private void OpenAbout() => SettingsWindow.Show(_settings).SelectAboutTab();

    private void WireEditorCopyToQuickAccess(EditorWindow win, FastQuickActionsWindow? originatingOverlay)
    {
        SD.Bitmap? pendingStandaloneBitmap = null;
        SD.Rectangle? pendingWorkingArea = null;

        win.CopyToQuickAccessStage = bitmap =>
        {
            if (originatingOverlay is { IsDisposed: false } card)
            {
                card.ReplaceImageFromEditor(bitmap);
                return card.PredictReturnSlotBounds();
            }

            pendingStandaloneBitmap?.Dispose();
            pendingStandaloneBitmap = bitmap;
            IntPtr hwnd = new System.Windows.Interop.WindowInteropHelper(win).Handle;
            SD.Rectangle work = hwnd != IntPtr.Zero
                ? WF.Screen.FromHandle(hwnd).WorkingArea
                : WF.Screen.FromPoint(WF.Cursor.Position).WorkingArea;
            pendingWorkingArea = work;
            return FastQuickActionsWindow.PredictSlotBounds(work, _settings);
        };

        win.CopyToQuickAccessReveal = () =>
        {
            if (originatingOverlay is { IsDisposed: false } card)
            {
                card.ComeBack();
                return;
            }

            if (pendingStandaloneBitmap is { } bmp)
            {
                pendingStandaloneBitmap = null;
                var overlay = new FastQuickActionsWindow(bmp, _settings, historyPath: null, targetWorkingArea: pendingWorkingArea);
                PerfLog.TrackFirstShown(overlay, "quick actions overlay");
                WireOverlay(overlay);
                overlay.Show();
            }
        };

        win.Closed += (_, _) =>
        {
            if (pendingStandaloneBitmap is { } leftover)
            {
                pendingStandaloneBitmap = null;
                leftover.Dispose();
            }
        };
    }

    private void OpenEditorFromOverlay(FastQuickActionsWindow overlay)
    {
        var win = EditorWindow.CreateForCapture(overlay.CloneImage(), _settings, _history);
        // Land on the same display as the card.
        win.GrowFrom(overlay.Bounds);
        TrackFirstRender(win, "editor window");
        // The card steps aside rather than being consumed: annotate, save, and the same
        // card comes back holding the annotated image, with Copy / drag-out still on it.
        // Pin still consumes its card — the pin is the card, relocated.
        overlay.StepAside();
        win.ImageCommitted += overlay.ReplaceImageFromEditor;
        WireEditorCopyToQuickAccess(win, originatingOverlay: overlay);
        win.Closed += (_, _) => overlay.ComeBack();
        try
        {
            win.Show();
        }
        catch (Exception ex)
        {
            // Closed never fires on a window that failed to open, and the card is already off
            // screen: out of the stack, auto-close paused, holding its full-size bitmap, with
            // no row or hotkey that can reach it again. Bring it back instead of stranding it.
            Log.Error("The annotate editor could not be opened", ex);
            overlay.ComeBack();
            ShowBalloon("Couldn't open the editor", FriendlyError.For(ex), ToastSeverity.Error);
        }
    }

    /// <summary>
    /// Hides or restores every pin. Both this and <see cref="ClosePinsFlow"/> are bound to a
    /// global hotkey and a tray row that are always enabled, and both used to return in
    /// silence with no pin on screen -- indistinguishable from a hotkey that never registered.
    /// The sibling flow already says "No capture in history to pin."; these say the same kind
    /// of thing.
    /// </summary>
    private void TogglePinsFlow() => PinCommand(FastPinWindow.ToggleAllVisibility);

    private void ClosePinsFlow() => PinCommand(FastPinWindow.CloseAll);

    private void PinCommand(Action command)
    {
        if (!FastPinWindow.AnyOpen)
        {
            ShowBalloon("Pins", "No pinned screenshots on screen.", ToastSeverity.Info, holdLong: true);
            return;
        }

        command();
    }

    /// <summary>
    /// Pins the newest capture in history. The point is to get a reference back on screen
    /// without opening History and hunting for it, so an empty history is a prerequisite not
    /// met rather than a failure -- the same shape as "No previous region yet".
    /// </summary>
    private async void PinLastFlow()
    {
        string? path;
        try
        {
            // Off the UI thread: GetItems enumerates the history folder, and a five-thousand
            // file history would otherwise stall the hotkey press that asked for it.
            // Recordings live in the same folder and sort in with the screenshots, so the
            // newest entry after a recording is an .mp4 -- which loaded as "It is not an
            // image WinShot can read" for a command the user invoked as Pin last screenshot.
            path = await Task.Run(() =>
                _history.GetItems().FirstOrDefault(p => !HistoryService.IsVideo(p)));
        }
        catch (Exception ex)
        {
            Log.Error("Could not read history for Pin last screenshot", ex);
            ShowBalloon("Pin", FriendlyError.For(ex), ToastSeverity.Error);
            return;
        }

        if (path is null)
        {
            ShowBalloon("Pin", "No capture in history to pin.", ToastSeverity.Info, holdLong: true);
            return;
        }

        if (await LoadBitmapCopyAsync(path) is not SD.Bitmap bmp)
            return;

        ShowPin(bmp);
    }

    private void PinFromOverlay(FastQuickActionsWindow overlay)
    {
        // The pin is the card, relocated: it grows out of the card's own rectangle, and the
        // card goes without its exit flight so there are never two of the same capture.
        // When the grow is refused -- card and pin on different monitors -- the card keeps
        // its ordinary flight instead, so the gesture is never a hard cut at both ends.
        // Either way the card is dismissed by a pin, exactly as it always has been; that is
        // why the card's outline-to-solid pin swap is instant rather than a 140 ms
        // cross-fade, so the glyph reads solid for the length of the exit instead of racing it.
        ShowPin(overlay.CloneImage(), out bool grew, overlay.CardScreenBounds);
        if (grew)
            overlay.CloseWithoutMotion();
        else
            overlay.Close();
    }

    /// <summary>
    /// Every pin App raises is created here. The pencil chip itself is wired once at startup
    /// on <see cref="FastPinWindow.DefaultEditHandler"/>, so a pin built anywhere else -- the
    /// recording completion card -- gets a working Edit too.
    /// </summary>
    private FastPinWindow ShowPin(SD.Bitmap image, string perfLabel = "pin window") =>
        ShowPin(image, out _, null, perfLabel);

    /// <summary>
    /// The same pin, grown out of an on-screen rectangle -- the quick-actions card, when the
    /// pin was raised from it. <paramref name="grew"/> reports whether the grow was accepted;
    /// <see cref="FastPinWindow.GrowFrom"/> refuses it across monitors, and that answer is
    /// what tells the card whether to skip its own exit flight.
    /// </summary>
    private FastPinWindow ShowPin(
        SD.Bitmap image, out bool grew, SD.Rectangle? growFrom, string perfLabel = "pin window")
    {
        var win = new FastPinWindow(image, _settings);
        grew = growFrom is { } origin && win.GrowFrom(origin);
        PerfLog.TrackFirstShown(win, perfLabel);
        win.Show();
        return win;
    }

    /// <summary>The pin's pencil chip: the handoff Annotate already performs from the card,
    /// with the pin left on screen and the editor given its own copy.</summary>
    private void OpenEditorFromPin(SD.Bitmap image, SD.Rectangle? pinBounds)
    {
        var win = EditorWindow.CreateForCapture(image, _settings, _history);
        // Use the pin's monitor and the same entrance as the overlay.
        if (pinBounds is SD.Rectangle where) win.GrowFrom(where);
        WireEditorCopyToQuickAccess(win, originatingOverlay: null);
        TrackFirstRender(win, "editor window");
        win.Show();
    }

    private async void OcrFromOverlay(FastQuickActionsWindow overlay)
    {
        using var job = HoldWorkerJob();
        try
        {
            using var image = overlay.CloneImage();
            // The card is right there and holds the image the text came from, so it says so
            // itself instead of raising a toast somewhere else on screen.
            await RunOcrToClipboard(image, card: overlay);
        }
        catch (Exception ex)
        {
            Log.Error("OCR from overlay failed", ex);
            ShowBalloon("OCR failed", FriendlyError.For(ex), ToastSeverity.Error);
        }
    }

    private void BackgroundFromOverlay(FastQuickActionsWindow overlay)
    {
        var win = new BackgroundComposerWindow(
            overlay.CloneImage(),
            _settings,
            _history,
            onApply: bmp => overlay.ReplaceImageFromEditor(bmp));
        TrackFirstRender(win, "background window");
        overlay.StepAside();
        win.Closed += (_, _) => overlay.ComeBack();
        try
        {
            win.Show();
        }
        catch (Exception ex)
        {
            Log.Error("The background composer could not be opened", ex);
            overlay.ComeBack();
            ShowBalloon("Couldn't open Background", FriendlyError.For(ex), ToastSeverity.Error);
        }
    }

    internal VideoEditorWindow CreateVideoEditorForCard(
        string filePath,
        FastQuickActionsWindow card,
        SD.Rectangle workingArea)
    {
        var editor = new VideoEditorWindow(filePath, _settings, _history, workingArea);
        editor.ExportCompleted = exportedPath =>
        {
            _ = UpdateMediaCardAsync(card, exportedPath);
        };
        return editor;
    }

    private static async Task UpdateMediaCardAsync(FastQuickActionsWindow card, string exportedPath)
    {
        try
        {
            if (card.BeginMediaFileUpdate(exportedPath) is not int revision)
                return;

            (SD.Bitmap thumb, TimeSpan? duration) = await VideoThumbnail.CreateWithDurationAsync(exportedPath);
            await card.CompleteMediaFileUpdateAsync(revision, thumb, duration);
        }
        catch (Exception ex)
        {
            Log.Error($"Could not refresh Quick Access card after exporting {exportedPath}", ex);
        }
    }

    private void EditFromHistory(string path) => OpenEditorForFile(path);

    private async void OpenEditorForFile(string path)
    {
        try
        {
            ThemeResources.EnsureLoaded();
            var editor = await TrackWorkerJob(CreateFileEditorAsync(path, _settings, _history));
            if (editor is EditorWindow ew)
                WireEditorCopyToQuickAccess(ew, originatingOverlay: null);
            TrackFirstRender(editor, "editor window");
            editor.Show();
            if (editor.WindowState == WindowState.Minimized) editor.WindowState = WindowState.Normal;
            if (!editor.Activate())
                SetForegroundWindow(new System.Windows.Interop.WindowInteropHelper(editor).Handle);
        }
        catch (Exception ex)
        {
            Log.Error($"Could not open {path}", ex);
            ShowBalloon("Could not open " + Path.GetFileName(path), FriendlyError.For(ex), ToastSeverity.Error);
        }
    }

    [DllImport("user32.dll")]
    private static extern bool SetForegroundWindow(IntPtr window);

    internal static async Task<Window> CreateFileEditorAsync(string path, SettingsService settings, HistoryService history)
    {
        // Media editors and EditorWindow already place themselves on the pointer monitor.
        switch (Path.GetExtension(path).ToLowerInvariant())
        {
            case ".mp4": return new VideoEditorWindow(path, settings, history);
            case ".gif": return new GifEditorWindow(path, settings, history);
            case ".winshot": return EditorWindow.OpenProject(path, settings, history)
                ?? throw new InvalidDataException("Could not restore the WinShot project.");
        }

        var bitmap = await Task.Run(() => LoadEditorBitmap(path));
        try { return EditorWindow.CreateForCapture(bitmap, settings, history); }
        catch { bitmap.Dispose(); throw; }
    }

    private static SD.Bitmap LoadEditorBitmap(string path)
    {
        // Windows Imaging Component picks up installed WebP, HEIF and AV1 extensions.
        if (Path.GetExtension(path).ToLowerInvariant() is not (".ico" or ".webp" or ".heic" or ".heif" or ".avif"))
            return HistoryImageLoader.LoadDetachedBitmap(path);
        using var stream = File.OpenRead(path);
        var decoder = System.Windows.Media.Imaging.BitmapDecoder.Create(stream,
            System.Windows.Media.Imaging.BitmapCreateOptions.None, System.Windows.Media.Imaging.BitmapCacheOption.None);
        var frame = decoder.Frames.MaxBy(f => (long)f.PixelWidth * f.PixelHeight)!;
        return CaptureService.CopyToDetachedArgb(frame);
    }

    private async void PinFromHistory(string path)
    {
        if (await LoadBitmapCopyAsync(path) is SD.Bitmap bmp)
            ShowPin(bmp);
    }

    private async void RestoreFromHistory(string path)
    {
        if (await LoadBitmapCopyAsync(path) is SD.Bitmap bmp)
            ShowOverlay(bmp, path);
    }

    private async void PinMultipleFromHistory(IReadOnlyList<string> paths)
    {
        foreach (string path in paths)
        {
            if (await LoadBitmapCopyAsync(path) is not SD.Bitmap bmp)
                continue;

            ShowPin(bmp, "history pin window");
        }
    }

    /// <summary>Loads an image as a detached copy so the file on disk stays unlocked.</summary>
    private async Task<SD.Bitmap?> LoadBitmapCopyAsync(string path)
    {
        try
        {
            return await Task.Run(() =>
            {
                using var fromDisk = new SD.Bitmap(path);
                return new SD.Bitmap(fromDisk);
            });
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to load image {path}", ex);
            ShowBalloon("Couldn't open that file", "It is not an image WinShot can read.", ToastSeverity.Error);
            return null;
        }
    }

    private static double SystemDpiScale
    {
        get { try { return GetDpiForSystem() / 96.0; } catch { return 1.0; } }
    }

    /// <summary>
    /// The app's one feedback channel. Everything except "update available" goes to the
    /// in-app toast at the tray corner: the shell balloon renders "Save failed" and
    /// "Copied to clipboard" identically, and Focus Assist swallows it whole with no window
    /// to fall back to. Only one toast at a time — <see cref="ToastWindow"/> enforces that
    /// itself, for every caller, not just this one.
    /// </summary>
    internal void ShowBalloon(
        string title, string message, ToastSeverity severity = ToastSeverity.Info, bool holdLong = false) =>
        ShowToast(title, message, anchor: null, onOpen: null, severity, holdLong);

    /// <summary>
    /// One message whose body keeps changing — a download percentage — not twenty messages.
    /// Re-showing a toast builds a new window and disposes the old one outright, so a
    /// progress readout replayed the 280 ms entrance twenty times and announced itself to a
    /// screen reader on each one. Updating the live card in place is what progress means.
    /// </summary>
    private void ShowProgressToast(string title, string message)
    {
        if (!ToastWindow.TryUpdateBody(title, message))
            ShowBalloon(title, message, holdLong: true);
    }

    /// <summary>
    /// A routine success — text recognised, capture copied, capture saved — confirmed in
    /// whichever channel the user chose for that action. Off means off, tray beat included:
    /// someone who silenced "Copied" is not asking for a quieter "Copied".
    /// </summary>
    /// <remarks>
    /// Only successes come through here. <see cref="ShowBalloon"/> stays the path for
    /// failures, which are never silenced by a preference about confirmations.
    /// </remarks>
    /// <returns>The toast that went up, or null when the style silenced it or the shell
    /// balloon answered instead. A caller holding a working state needs to know which.</returns>
    private ToastWindow? NotifyAction(
        NotifiedAction action,
        string title,
        string message,
        SD.Point? anchor = null,
        Action? onOpen = null,
        ToastSeverity severity = ToastSeverity.Success,
        bool holdLong = false,
        bool trayBeat = false,
        ToastExtras? extras = null)
    {
        ToastWindow? shown = null;
        switch (NotificationStyle.For(action, _settings.Current))
        {
            case NotificationStyle.Off:
                return null;
            // A shell balloon needs a visible NotifyIcon to come out of. With "Show icon"
            // off the NotifyIcon is alive but invisible and ShowBalloonTip is a silent
            // no-op, so the user picks a confirmation channel and gets nothing. Fall back
            // to the in-app toast, which needs no tray at all.
            case NotificationStyle.System when _tray is { Visible: true }:
                // The shell notification carries no buttons, so an action (the OCR "Open
                // link") is lost here by construction. The text is already on the clipboard.
                ShowShellBalloon(title, message, severity);
                break;
            default:
                shown = ShowToast(title, message, anchor, onOpen, severity, holdLong, extras);
                break;
        }

        if (trayBeat)
            PlayTrayConfirmation();

        return shown;
    }

    /// <summary>
    /// The one way to put a toast on screen, for callers outside App as well: it is what
    /// carries the dispose-on-throw guard and the tray-balloon fallback, so a window that
    /// fails to create still tells the user something instead of leaking a form and going
    /// quiet. Silently does nothing when there is no running App (tests).
    /// </summary>
    internal static void Toast(
        string title, string message, SD.Point? anchor = null, Action? onOpen = null,
        ToastSeverity severity = ToastSeverity.Info, bool holdLong = false)
    {
        if (Current is App app)
            app.ShowToast(title, message, anchor, onOpen, severity, holdLong);
    }

    /// <summary>Returns the toast that went up, or null when the balloon fallback ran. A
    /// caller that put up a working state needs the handle to take it down again when its
    /// result is not itself a toast.</summary>
    private ToastWindow? ShowToast(
        string title, string message, SD.Point? anchor, Action? onOpen, ToastSeverity severity,
        bool holdLong = false, ToastExtras? extras = null)
    {
        try
        {
            var shown = new ToastWindow(title, message, anchor, onOpen, severity, holdLong, extras);
            try
            {
                // Showing is what replaces whatever toast was already up.
                shown.Show();
            }
            catch
            {
                // A form that never made it on screen is not the live toast, and nothing else
                // will ever dispose it — the fallback below is what the user sees instead.
                shown.Dispose();
                throw;
            }
            return shown;
        }
        catch (Exception ex)
        {
            // The toast is a window and a window can fail to create; the balloon is the one
            // piece of feedback that never needs one — as long as the tray icon is showing.
            // When it is not there is nowhere left to put this, and the log is the record.
            Log.Error("Toast failed; falling back to the tray balloon", ex);
            ShowShellBalloon(title, message, severity);
            return null;
        }
    }

    /// <summary>The Windows tray balloon, kept for the one message that is clickable from
    /// the shell itself: an available update, which installs on click.</summary>
    private void ShowShellBalloon(string title, string message, ToastSeverity severity = ToastSeverity.Info) =>
        _tray?.ShowBalloonTip(3000, title, message, severity switch
        {
            // The fallback runs on the one path where a window failed to create, which is
            // exactly when the user most needs to know a save failed rather than succeeded.
            ToastSeverity.Error => WF.ToolTipIcon.Error,
            ToastSeverity.Success => WF.ToolTipIcon.Info,
            _ => WF.ToolTipIcon.Info,
        });

    // ---- Updates ----------------------------------------------------------

    private FirstRunWelcomeWindow? _welcome;

    /// <summary>
    /// The first launch, once. Three rows that RUN the commands rather than describing them,
    /// so the user's first capture happens inside onboarding — which is the only part of a
    /// tour anyone remembers.
    /// </summary>
    private void ShowFirstRunWelcome()
    {
        if (_welcome is not null || _settings.Current.HasCompletedFirstRun)
            return;

        // Written before the window opens: if anything below throws, or the process dies
        // mid-onboarding, the user is not taught the same lesson again on every launch.
        _settings.Current.HasCompletedFirstRun = true;
        try { _settings.Save(); } catch (Exception ex) { Log.Error("Failed to record first run", ex); }

        try
        {
            var s = _settings.Current;
            var actions = new List<FirstRunWelcomeWindow.WelcomeAction>
            {
                new("\uE7C5", "Capture a region", HintFor(s.HotkeyCaptureRegion), () => QueueCaptureCommand("capture-area")),
                new("\uE714", "Record the screen", HintFor(s.HotkeyRecord), RecordFlow),
                new("\uE8D2", "Extract text", HintFor(s.HotkeyOcr), () => QueueCaptureCommand("ocr")),
            };

            _welcome = new FirstRunWelcomeWindow(TrayAnchorPoint(), actions, () => _welcome = null);
            _welcome.Show();
        }
        catch (Exception ex)
        {
            Log.Error("First-run welcome could not be shown", ex);
            _welcome = null;
        }
    }

    private static string HintFor(string? gesture) =>
        string.IsNullOrWhiteSpace(gesture) ? "No shortcut set" : gesture;

    /// <summary>
    /// A point on the notification area, for the welcome bubble's tail. The tray icon has no
    /// public rectangle, so this uses the notification area's own window — and falls back to
    /// the taskbar corner, which is where it is even when Shell_TrayWnd cannot be found.
    /// </summary>
    private static SD.Point? TrayAnchorPoint()
    {
        try
        {
            IntPtr tray = FindWindow("Shell_TrayWnd", null);
            if (tray != IntPtr.Zero)
            {
                IntPtr notify = FindWindowEx(tray, IntPtr.Zero, "TrayNotifyWnd", null);
                if (notify != IntPtr.Zero && GetWindowRect(notify, out NativeRect r))
                    return new SD.Point((r.Left + r.Right) / 2, r.Top);
            }
        }
        catch (Exception ex)
        {
            Log.Error("Could not locate the notification area for the welcome bubble", ex);
        }

        SD.Rectangle area = WF.Screen.PrimaryScreen?.WorkingArea ?? SD.Rectangle.Empty;
        return area.IsEmpty ? null : new SD.Point(area.Right - 60, area.Bottom);
    }

    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    private struct NativeRect
    {
        public int Left, Top, Right, Bottom;
    }

    [DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private static extern IntPtr FindWindow(string? className, string? windowName);

    [DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    private static extern IntPtr FindWindowEx(IntPtr parent, IntPtr after, string? className, string? windowName);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hwnd, out NativeRect rect);

    /// <summary>
    /// The installer swaps WinShot.exe under the running process and relaunches it, so the
    /// only thing the user saw was the app vanishing and coming back. Comparing the stored
    /// version to this build's is what turns that into "Updated to 1.4.0".
    /// </summary>
    private void AnnounceCompletedUpdate()
    {
        string current = AppInfo.Version;
        string previous = _settings.Current.LastRunVersion;
        if (string.Equals(previous, current, StringComparison.Ordinal))
            return;

        _settings.Current.LastRunVersion = current;
        // Quietly: Changed re-registers all fifteen global hotkeys, and OnStartup registered
        // them a few lines ago. Nothing subscribed cares that a version string moved.
        try { _settings.SaveQuietly(); } catch (Exception ex) { Log.Error("Failed to record the running version", ex); }

        // A first run has nothing to compare against, and announcing "updated" to someone who
        // just installed WinShot would be a lie.
        if (string.IsNullOrEmpty(previous))
            return;

        ShowBalloon($"Updated to {current}", $"You were on {previous}. See what changed in Settings, About.", ToastSeverity.Success, holdLong: true);
    }

    /// <summary>Silent startup poll: only surfaces UI when a newer release is found.</summary>
    private async Task StartupUpdateCheckAsync()
    {
        var result = await UpdateService.CheckAsync();
        if (result.State == UpdateState.UpdateAvailable)
            await Dispatcher.InvokeAsync(() => OnUpdateAvailable(result));
    }

    /// <summary>Manual "Check for updates…" — reports the outcome either way.</summary>
    private async Task CheckForUpdatesFlowAsync()
    {
        if (UpdateService.IsStoreManaged)
        {
            ShowBalloon("Managed by Microsoft Store", "WinShot updates automatically through Microsoft Store.");
            return;
        }

        // A GitHub round trip routinely outlives the 1.7 s a plain Info toast dwells, so the
        // working state used to vanish mid-check and leave the user on a silent screen
        // wondering whether the menu item registered.
        ShowBalloon("Checking for updates…", "Asking GitHub for the latest release.", holdLong: true);
        var result = await UpdateService.CheckAsync();
        await Dispatcher.InvokeAsync(() =>
        {
            switch (result.State)
            {
                case UpdateState.UpdateAvailable:
                    OnUpdateAvailable(result);
                    break;
                case UpdateState.UpToDate:
                    ShowBalloon("Up to date", "You're on the latest version.", ToastSeverity.Success);
                    break;
                default:
                    Log.Error($"Update check failed: {result.Message}");
                    // UpdateService already turned the cause into a friendly line ("GitHub
                    // returned 403.", "No Setup.exe asset on the latest release."). Asserting a
                    // connectivity problem sent the user to fix a network that was fine.
                    ShowBalloon(
                        "Update check failed",
                        string.IsNullOrWhiteSpace(result.Message)
                            ? "WinShot couldn't reach GitHub. Try again in a moment."
                            : result.Message,
                        ToastSeverity.Error);
                    break;
            }
        });
    }

    private void OnUpdateAvailable(UpdateCheckResult result)
    {
        _pendingUpdate = result;
        ShowUpdateMenuItem(result);
        ShowShellBalloon("Update available", $"WinShot {result.LatestVersion} is ready — click to install.");
    }

    private void ShowUpdateMenuItem(UpdateCheckResult result)
    {
        if (_updateMenuItem is not null)
        {
            _updateMenuItem.Text = $"Install update ({result.LatestVersion})";
            _updateMenuItem.Visible = true;
        }
    }

    private async Task InstallPendingUpdateAsync()
    {
        var update = _pendingUpdate;
        if (update?.DownloadUrl is null || _updateInProgress) return;
        _updateInProgress = true;
        try
        {
            // Downloading an installer outlives a check for one, so it holds at least as
            // long: without this the working state vanished and the user watched a silent
            // screen until the app exited and the installer took over.
            ShowBalloon("Downloading update…", "WinShot restarts once it is installed.", holdLong: true);
            int lastShownPercent = 0;
            await UpdateService.DownloadAndLaunchAsync(
                update.DownloadUrl,
                update.LatestVersion ?? "latest",
                onProgress: fraction =>
                {
                    if (fraction is not double value) return;
                    int percent = (int)Math.Round(value * 100);
                    // Re-showing the toast replaces the one on screen; every byte would
                    // rebuild a window, so only move in visible steps.
                    if (percent < lastShownPercent + 5 && percent < 100) return;
                    lastShownPercent = percent;
                    Dispatcher.InvokeAsync(() => ShowProgressToast(
                        "Downloading update…",
                        $"{percent}% of WinShot {update.LatestVersion}. It restarts once installed."));
                });
            // Reached only when the installer launched (failures throw). Exit so it can replace our
            // files; the installer relaunches WinShot itself.
            await Dispatcher.InvokeAsync(Shutdown);
        }
        catch (UpdateVerificationException ex)
        {
            Log.Error("Update verification failed", ex);
            _updateInProgress = false;
            await Dispatcher.InvokeAsync(() => ShowBalloon("Update failed", "The download did not verify. Nothing was installed.", ToastSeverity.Error));
        }
        catch (Exception ex)
        {
            Log.Error("Update install failed", ex);
            _updateInProgress = false;
            await Dispatcher.InvokeAsync(() => ShowBalloon("Update failed", "The installer could not start. The details are in the log.", ToastSeverity.Error));
        }
    }

    [DllImport("user32.dll")]
    private static extern uint GetDpiForSystem();
}

internal sealed class DirectEditCaptureTestHooks
{
    public Action<EditorWindow>? ConfigureEditor { get; init; }
    public Action<EditorWindow>? EditorShown { get; init; }
    public Func<SD.Bitmap, Task>? HistoryWork { get; init; }
    public Func<SD.Bitmap, Task>? AutoCopyWork { get; init; }
}

internal static class StartupBindings
{
    internal static List<string> RegisterAll(this HotkeyManager manager, Settings s, Action<string> dispatch)
    {
        manager.UnregisterAll();
        var failed = new List<string>();
        var claimed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        void Reg(string gesture, string command)
        {
            // Empty = the user unbound this action on purpose: no hotkey registered, and NOT a
            // "failed" one (so it never triggers the "Some hotkeys unavailable" warning).
            if (string.IsNullOrWhiteSpace(gesture)) return;
            // The same gesture twice cannot both register: Windows fails the second one, which
            // lands in `failed` and drives the retry path — three passes that each unregister
            // every hotkey and wait 2s, then the error toast, re-run on every settings save.
            // HotkeyAssignmentValidator stops the Settings UI producing that state; a
            // hand-edited settings.json still can, so the duplicate is a no-op here instead.
            string claim = HotkeyManager.TryParseGesture(gesture, out var mods, out var key)
                ? $"{(int)mods}:{(int)key}"
                : gesture.Trim();
            if (!claimed.Add(claim)) return;
            if (!manager.Register(gesture, () => dispatch(command))) failed.Add(gesture);
        }
        Reg(s.HotkeyCaptureRegion, "capture-area");
        Reg(s.HotkeyCaptureWindow, "capture-window");
        Reg(s.HotkeyCaptureFullscreen, "capture-fullscreen");
        Reg(s.HotkeyRecord, "record");
        Reg(s.HotkeyOcr, "ocr");
        Reg(s.HotkeyScrolling, "scrolling");
        Reg(s.HotkeyCapturePrevious, "capture-previous");
        Reg(s.HotkeyAllInOne, "all-in-one");
        Reg(s.HotkeyHistory, "history");
        Reg(s.HotkeySelfTimer, "self-timer");
        Reg(s.HotkeyLoadClipboard, "clipboard");
        Reg(s.HotkeyMeasure, "measure");
        Reg(s.HotkeyPickColor, "pick-color");
        Reg(s.HotkeyPinToggleVisibility, "pins-toggle");
        Reg(s.HotkeyPinCloseAll, "pins-close");
        Reg(s.HotkeyPinLast, "pin-last");

        // The rest of the tray's commands, bound through the ShortcutBindings dictionary
        // rather than a Settings field each. Unbound actions are absent from it, so this
        // registers only what the user actually asked for.
        foreach ((string id, string command) in BindableCommands())
        {
            if (s.ShortcutBindings.TryGetValue(id, out string? gesture))
                Reg(gesture, command);
        }
        return failed;
    }

    /// <summary>
    /// Every command that can be bound but has no dedicated Hotkey* field. The ids match
    /// SettingsTruthCatalog.ExecutableShortcutIds, which the truth-catalog test pins, so a
    /// row can never appear in Settings without something here to run it.
    /// </summary>
    internal static IEnumerable<(string Id, string Command)> BindableCommands()
    {
        yield return ("capture-window-background", "capture-window-background");
        yield return ("capture-display", "capture-display");
        yield return ("record-display", "record-display");
        yield return ("scroll-horizontal", "scroll-horizontal");
        yield return ("scroll-up", "scroll-up");
        yield return ("open-image", "open-image");
        yield return ("pin-to-screen", "pin-file");
        yield return ("restore-last", "restore");
        yield return ("unlock-pins", "pins-unlock");
        yield return ("toggle-desktop-icons", "desktop-icons");
        yield return ("settings", "settings");
        yield return ("about", "about");
    }
}
