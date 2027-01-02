using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace WinShot.Core;

public class Settings
{
    public string SaveFolder { get; set; } =
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyPictures), "WinShot");

    public string ImageFormat { get; set; } = "png";
    /// <summary>Migration seed only. Superseded by the after-capture matrix's
    /// <see cref="ScreenshotCopy"/>; kept so an upgrade preserves the old choice.</summary>
    public bool AutoCopyToClipboard { get; set; } = true;

    /// <summary>False until the first-run welcome bubble has been shown once. Set the moment
    /// it appears, so a crash mid-onboarding does not re-teach the user on every launch.</summary>
    public bool HasCompletedFirstRun { get; set; }

    /// <summary>The version that last ran. An update replaces the exe underneath a running
    /// WinShot and relaunches it, so this is the only way the new process can tell it just
    /// arrived and say "Updated to X" instead of starting in silence.</summary>
    public string LastRunVersion { get; set; } = "";

    /// <summary>Bumped by a migration that reshapes existing settings. 0 = a file written
    /// before the after-capture matrix replaced the single-choice combo.</summary>
    public int SettingsSchemaVersion { get; set; }
    public int OverlayAutoCloseSeconds { get; set; } = 0; // 0 = stay until dismissed
    public int HistoryLimit { get; set; } = 200;

    public string HotkeyCaptureRegion { get; set; } = "Ctrl+Shift+1";
    public string HotkeyCaptureWindow { get; set; } = "Ctrl+Shift+8";
    public string HotkeyCaptureFullscreen { get; set; } = "Ctrl+Shift+2";
    public string HotkeyRecord { get; set; } = "Ctrl+Shift+3";
    public string HotkeyOcr { get; set; } = "Ctrl+Shift+4";
    public string HotkeyScrolling { get; set; } = "Ctrl+Shift+5";

    public int RecordingFps { get; set; } = 30;
    public int GifFps { get; set; } = 12;
    public bool RecordAudio { get; set; } = false;
    public bool LaunchAtStartup { get; set; } = false;
    public bool MorphIcons { get; set; } = true;

    // Naming & output
    public string FileNameTemplate { get; set; } = "WinShot {date} at {time}";
    public int NextCounter { get; set; } = 1;          // consumed by the {n} token
    public bool DownscaleHiDpi { get; set; } = false;  // halve captures taken on >100% DPI displays

    // Capture behavior
    /// <summary>Migration seed only. Superseded by the after-capture matrix; still the
    /// vocabulary for per-invocation overrides (tray commands, winshot:// ?then=).</summary>
    public string PostCaptureAction { get; set; } = "overlay"; // overlay | copy | save | edit | pin | background
    public int SelfTimerSeconds { get; set; } = 3;
    public string LastCaptureRegion { get; set; } = "";        // "x,y,w,h" physical screen px
    public bool HideDesktopIconsDuringCapture { get; set; } = false;
    public string HotkeyCapturePrevious { get; set; } = "Ctrl+Shift+6";

    /// <summary>Editor eraser mode. Survey persists this ('eraserMode') and defaults to partial.</summary>
    public bool EraserPartial { get; set; } = true;
    /// <summary>Editor: moving marks snap their edges and centres to other marks (Shift+S toggles).</summary>
    public bool EditorSnapping { get; set; } = true;

    // Editor view: Survey persists the zoom MODE and the manual scale and restores them on
    // load (zoomController.js:9, :18-21, :36-71; PDFViewer.jsx:916-937, :7856-7863).
    public string EditorZoomMode { get; set; } = "Fit";   // Fit | FitWidth | FitHeight | Free
    public double EditorManualZoom { get; set; } = 1.0;
    public string HotkeyAllInOne { get; set; } = "Ctrl+Shift+7";
    // Unbound by default: Ctrl+Shift+1..8 are taken and there is no obvious ninth. The
    // self-timer was reachable only from a tray row with an empty shortcut column.
    public string HotkeySelfTimer { get; set; } = "";
    // Also unbound by default. Editing an image someone sent you meant saving it to disk
    // first, because nothing in the app ever read an image out of the clipboard.
    public string HotkeyLoadClipboard { get; set; } = "";
    public string HotkeyMeasure { get; set; } = "Ctrl+Shift+9";
    public string HotkeyPickColor { get; set; } = "Alt+C";

    /// <summary>How far a pixel may drift from the one under the cursor and still count as
    /// the same object, 0-255. PowerToys' tuned default for the summed-L1 metric; the mouse
    /// wheel moves it live in Measure mode, and this is where that lands.</summary>
    public int MeasureTolerance { get; set; } = 30;

    // Extra shortcut catalog entries that mirror CleanShot's full Shortcuts list but are not yet
    // wired to behavior. Keyed by the catalog's stable action id -> gesture (e.g. "Ctrl+Alt+P").
    // Unassigned actions are simply absent. Real/global hotkeys keep their own fields above.
    public Dictionary<string, string> ShortcutBindings { get; set; } = new();

    /// <summary>The user's own palette, newest first, capped at SavedColors.MaxCount. Runtime
    /// state rather than a settings control: it is written by picking a colour, never typed.</summary>
    public List<string> SavedColors { get; set; } = new();

    /// <summary>Editor: the pinned tools dock (Survey pinnedTools.js), each pin a tool with its
    /// own settings, in dock order. Runtime state, written by pinning, never typed.</summary>
    public List<PinnedToolSetting> EditorPinnedTools { get; set; } = new();

    /// <summary>Editor: the tool keys the user changed in the shortcut list, by row label
    /// ("Polyline" -> "Shift+K"). Shipped keys are absent.</summary>
    public Dictionary<string, string> EditorToolKeyBindings { get; set; } = new();

    /// <summary>Editor: which side of the canvas the pinned tools dock sits on (Left, Right, Bottom).</summary>
    public string EditorPinDock { get; set; } = "Left";

    /// <summary>Hide every pin, or bring them all back.</summary>
    public string HotkeyPinToggleVisibility { get; set; } = "";

    /// <summary>Dismiss every pin at once.</summary>
    public string HotkeyPinCloseAll { get; set; } = "";

    /// <summary>Pin the most recent capture without going through History.</summary>
    public string HotkeyPinLast { get; set; } = "";

    // Recording extras
    public bool RecordSystemAudio { get; set; } = false;
    public bool ShowClickHighlights { get; set; } = false;
    public bool ShowKeystrokes { get; set; } = false;
    public bool KeystrokesCommandOnly { get; set; } = false; // suppress plain typing, keep chords
    public string KeystrokePosition { get; set; } = RecordingOptions.KeystrokeDefaultPosition;
    public bool HideCursorWhenTyping { get; set; } = false;
    public int RecordingCountdownSeconds { get; set; } = 0;
    public bool CaptureCursor { get; set; } = true;
    public string WebcamOverlayPosition { get; set; } = "off"; // off | top-left | top-right | bottom-left | bottom-right | fullscreen
    // Position doubles as the on/off flag, so switching the webcam off from the recording HUD
    // would erase the corner. The last position that was not "off" is kept here instead.
    public string WebcamOverlayCorner { get; set; } = RecordingOptions.WebcamDefaultCorner;
    public int WebcamOverlaySizePercent { get; set; } = RecordingOptions.DefaultWebcamSizePercent;
    // Device picks and encode quality live here, not on the recording HUD: the HUD carries the
    // five things that change per take, and these three are set once and kept.
    public string RecordingMicrophoneDevice { get; set; } = ""; // "" = the system default input
    public string RecordingWebcamDevice { get; set; } = "";     // "" = the first camera found
    public int RecordingVideoQuality { get; set; } = RecordingOptions.DefaultVideoQuality;

    // OCR
    public bool OcrAutoCopy { get; set; } = true;
    public bool OcrShowCard { get; set; } = true;
    public int OcrDismissSeconds { get; set; } = 5;
    public bool OcrDetectQr { get; set; } = true;
    public bool OcrJoinLines { get; set; } = false;
    /// <summary>Offer to open a detected web link on the OCR card.</summary>
    public bool OcrDetectLinks { get; set; } = true;

    /// <summary>BCP-47 recognizer language, or "auto" to follow the user profile.</summary>
    public string OcrLanguage { get; set; } = "auto";

    // History
    public bool HistoryEnabled { get; set; } = true;   // false = keep nothing; the privacy stop
    public int HistoryRetentionDays { get; set; } = 0; // 0 = count-based pruning only
    // 1-8 are taken by the capture hotkeys and 9 is reserved for measure mode.
    public string HotkeyHistory { get; set; } = "Ctrl+Shift+0";

    // Quick Access overlay (post-capture)
    public bool OverlayAutoClose { get; set; } = false; // CleanShot "Auto-close: Enable"; gates OverlayAutoCloseSeconds

    // General / app behavior
    public bool PlaySounds { get; set; } = false;       // capture/record sound effects
    public string ShutterSound { get; set; } = "default"; // which shutter sound to play
    public bool ShowTrayIcon { get; set; } = true;      // show the tray icon
    public bool CheckForUpdatesOnStartup { get; set; } = true; // poll GitHub Releases on launch

    // How each routine success confirms itself: "in-app" | "system" | "off".
    // Failures ignore these — see NotificationStyle.
    public string NotifyStyleOcr { get; set; } = NotificationStyle.InApp;
    public string NotifyStyleCopy { get; set; } = NotificationStyle.InApp;
    public string NotifyStyleSave { get; set; } = NotificationStyle.InApp;

    // The after-capture matrix: an independent set of actions per capture type, not a
    // single choice. Every one of these runs; see PostCaptureSet.
    // "Save" has no Recording cell because a recording is always written to the export
    // location — the temp file is its only other copy and the janitor reclaims it.
    public bool ScreenshotShowOverlay { get; set; } = true;
    public bool RecordingShowOverlay { get; set; } = true;
    public bool ScreenshotCopy { get; set; } = true;
    public bool RecordingCopy { get; set; } = false;
    public bool ScreenshotSave { get; set; } = false;
    public bool ScreenshotOpenAnnotate { get; set; } = false;
    public bool ScreenshotPin { get; set; } = false;
    public bool RecordingOpenEditor { get; set; } = false;

    // Screenshots
    public bool AddPixelBorder { get; set; } = false;   // TODO: wire behavior — add 1px border to screenshots
    public bool ConvertToSrgb { get; set; } = false;    // TODO: wire behavior — convert screenshots to sRGB color profile
    public string ScreenshotBackground { get; set; } = "none"; // none | wallpaper | gradient | color
    public string ScreenshotBackgroundColor { get; set; } = "#1C1C1E"; // used when ScreenshotBackground is "color"
    public bool ScreenshotBackgroundShadow { get; set; } = true; // drop shadow under the shot on that background
    public bool TrimWindowShadow { get; set; } = true;   // cut the shadowed wedges out of a rounded window capture's corners
    // Draws the live pointer into captures taken without the selection overlay (fullscreen,
    // display, self-timer, repeat-region). The overlay's own frozen snapshot never has one.
    public bool CursorOnScreenshots { get; set; } = false;
    public bool FreezeScreen { get; set; } = true;      // freeze the screen while selecting
    public bool ShowCrosshair { get; set; } = true;     // crosshair guides during selection
    public string CrosshairMode { get; set; } = "always";  // always | command | never — when crosshair is shown
    public bool ShowMagnifier { get; set; } = true;     // pixel magnifier during selection
    // Off = releasing the drag takes the shot. On = the release leaves an adjustable
    // selection you confirm with Enter/Done. Ctrl held at release picks the other one.
    public bool AdjustSelectionBeforeCapturing { get; set; } = false;
    // Window capture composites onto the wallpaper with padding and a shadow, which is what
    // a window shot is usually wanted for. "none" gives the bare rectangle, and so does
    // holding Shift as you take the shot.
    public string WindowCaptureBackground { get; set; } = "wallpaper"; // none | wallpaper
    public string WindowCapturePadding { get; set; } = "default";      // min | default | max
    // How many selector sessions have carried the first-run hint pill. Saturates at the cap.
    public int SelectorHintSessions { get; set; } = 0;

    // Quick Access overlay (extends the post-capture overlay block)
    public string OverlayPosition { get; set; } = "bottom-right"; // left | right | top | bottom | bottom-left | bottom-right
    public bool OverlayMoveToActiveScreen { get; set; } = true;
    public int OverlaySizePercent { get; set; } = 50;
    public string OverlayAutoCloseAction { get; set; } = "save-close"; // save-close | copy-close | close
    public bool OverlayCloseAfterDragging { get; set; } = true;
    public string OverlaySaveButtonBehavior { get; set; } = "export"; // export | ask

    // Recording extras (CleanShot Recording > General / Video / GIF)
    public bool ShowRecordingControls { get; set; } = true; // controls bar while recording
    public bool ShowRecordingTimer { get; set; } = false;   // display recording time in tray/control bar
    public bool ScaleHiDpiVideo { get; set; } = false;      // downscale HiDPI video to 1x
    public bool DoNotDisturbWhileRecording { get; set; } = false;
    public bool RememberLastSelection { get; set; } = false; // recording area
    public string LastRecordingRegion { get; set; } = "";   // "x,y,w,h" physical screen px
    public bool DimScreenWhileRecording { get; set; } = true;
    public string RecordingMaxResolution { get; set; } = "original"; // original | 4K | 1080p | 720p
    public bool RecordAudioMono { get; set; } = false;      // downmix microphone input
    /// <summary>Migration seed only. Superseded by the matrix's <see cref="RecordingOpenEditor"/>.</summary>
    public bool OpenVideoEditorAfterRecording { get; set; } = false;
    public int GifQuality { get; set; } = 80;               // 0..100 palette quality
    public string GifSize { get; set; } = "800";            // max GIF width (px) or "auto"
    public bool OptimizeGifs { get; set; } = true;          // palette reduction during encode

    // Annotate
    public bool InverseArrowDirection { get; set; } = false; // arrows point back at the drag start

    public bool SmoothPencil { get; set; } = true;           // freehand commits as a smoothed curve
    public bool RememberLastTool { get; set; } = false;      // TODO: wire behavior — background tool remembers last
    public bool DrawShadowOnObjects { get; set; } = true;    // TODO: wire behavior
    public bool AutoExpandCanvas { get; set; } = false;      // Add capture grows the canvas instead of dropping a floating image
    public bool ShowColorNames { get; set; } = false;        // TODO: wire behavior
    public bool AlwaysOnTop { get; set; } = false;           // annotation editor opens above other windows
    public bool ShowDockIcon { get; set; } = true;           // TODO: wire behavior

    // Background composer: named presets ("name=state;…") and the slot behind
    // "Apply previous settings", both in BackgroundComposerState's line format.
    public string BackgroundPresets { get; set; } = "";
    public string BackgroundLastUsed { get; set; } = "";

    // Pinned screenshots (CleanShot "Pin to screen")
    public bool PinnedRoundedCorners { get; set; } = true;
    public bool PinnedShadow { get; set; } = true;
    public bool PinnedBorder { get; set; } = false;

    // Advanced
    public bool AskForNameAfterCapture { get; set; } = false;
    public bool AddRetinaSuffix { get; set; } = true;         // TODO: wire behavior — add "@2x" suffix to HiDPI screenshots
    public string CopyToClipboardFormat { get; set; } = "file-image"; // TODO: wire behavior — file-image | file | image
    public bool AllInOneRememberLast { get; set; } = true;    // All-in-One restores the last selection

    /// <summary>
    /// The only supported way to write the webcam overlay position: it keeps
    /// <see cref="WebcamOverlayCorner"/> in step, so switching the overlay off (from the
    /// recording HUD or from Settings) still remembers the corner to restore when it comes
    /// back on. Assigning <see cref="WebcamOverlayPosition"/> directly loses that.
    /// </summary>
    public void SetWebcamOverlayPosition(string? position)
    {
        // Seed from the position being replaced before overwriting it. Every settings.json
        // written before WebcamOverlayCorner existed has no such key, so the corner reads back
        // as the C# initializer no matter which corner the user actually picked — the outgoing
        // WebcamOverlayPosition is the only place that choice still lives, and the first
        // "webcam off" would otherwise wipe it to the default.
        WebcamOverlayCorner = RecordingOptions.RememberedWebcamCorner(
            position,
            RecordingOptions.RememberedWebcamCorner(WebcamOverlayPosition, WebcamOverlayCorner));
        WebcamOverlayPosition = RecordingOptions.NormalizeWebcamPosition(position);
    }
}

[JsonSourceGenerationOptions(WriteIndented = true)]
[JsonSerializable(typeof(Settings))]
internal partial class SettingsJsonContext : JsonSerializerContext { }

public class SettingsService
{
    /// <summary>Test seam: redirects the settings folder so tests can NEVER touch the real
    /// %APPDATA%\WinShot\settings.json (a test suite writing defaults into the user's live
    /// settings is exactly the data-loss class this service guards against).</summary>
    internal static string? DirOverride;

    public static string Dir => DirOverride ?? Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "WinShot");

    private static string FilePath => Path.Combine(Dir, "settings.json");

    public Settings Current { get; private set; } = new();

    /// <summary>Raised after Save() so the app can re-register hotkeys etc.</summary>
    public event Action? Changed;

    /// <summary>True once Load() ran. Saves are refused before that — a Save() racing ahead
    /// of Load() would write pristine defaults over the user's file.</summary>
    public bool IsLoaded => _loaded;
    private bool _loaded;

    /// <summary>Set when a settings file EXISTED but could not be read even after retries and
    /// the backups. The unreadable file is preserved to settings.json.corrupt-* before the
    /// first subsequent save, so user data is never silently destroyed.</summary>
    private bool _unreadablePrimaryPreserved;
    private bool _preserveBeforeNextSave;

    public void Load()
    {
        _loaded = true;
        // Read BEFORE the load: a file that predates the matrix schema is an install that
        // already exists, and an existing install has met WinShot. Without this every
        // upgrading user would get the first-run onboarding bubble once, because
        // HasCompletedFirstRun is a new bool and new bools start false.
        bool upgradingInstall = File.Exists(FilePath) || File.Exists(FilePath + ".bak");
        LoadCore();
        if (upgradingInstall && Current.SettingsSchemaVersion < PostCaptureMigration.MatrixSchemaVersion)
            Current.HasCompletedFirstRun = true;
        // Reshape anything an older file predates (currently: the single-choice
        // "After screenshot" combo becoming the after-capture matrix). Runs before any
        // caller reads Current, so Settings and the capture flow never see the old shape.
        if (PostCaptureMigration.Apply(Current))
            Log.Info("Migrated settings to the after-capture matrix");
    }

    private void LoadCore()
    {
        // Transient torn reads are real: an exiting instance's exit-save can overlap a starting
        // instance's read during upgrades/restarts (install.ps1 relaunch). The primary is
        // replaced atomically, but the .bak rotation uses File.Copy, which is NOT atomic — a
        // reader can see a half-written backup. So the bounded retry must cover the backups
        // too, not just the primary. Falling back to defaults on a transient error is exactly
        // how user hotkeys get wiped — the next auto-save cements the defaults and then
        // rotates the backups past the good copy.
        if (TryLoadWithRetry(FilePath, out int attempt))
        {
            if (attempt > 1)
                Log.Info($"Loaded settings.json on retry attempt {attempt}");
            return;
        }
        foreach (string backup in new[] { FilePath + ".bak", FilePath + ".bak2" })
        {
            if (TryLoadWithRetry(backup, out attempt))
            {
                Log.Info($"Loaded settings from {Path.GetFileName(backup)} on attempt {attempt} (primary settings.json was missing or unreadable)");
                return;
            }
        }
        if (File.Exists(FilePath))
        {
            // A file exists but nothing was readable: run on defaults for this session, but
            // DO NOT let a save destroy the file before a copy of it is preserved.
            _preserveBeforeNextSave = true;
            Log.Error("settings.json exists but is unreadable (and backups failed) — running on defaults; " +
                      "the file will be preserved as settings.json.corrupt-* before any save");
        }
        Current = new Settings();
    }

    /// <summary>Bounded retry around one candidate file: 3 attempts, 150ms apart, so a reader
    /// racing a dying instance's exit-save (locked file or half-written copy) recovers instead
    /// of falling to defaults. A missing file short-circuits — it will not appear by waiting.</summary>
    private bool TryLoadWithRetry(string path, out int attempt)
    {
        for (attempt = 1; attempt <= 3; attempt++)
        {
            if (attempt > 1)
                Thread.Sleep(150);
            if (TryLoadFrom(path))
                return true;
            if (!File.Exists(path))
                return false;
        }
        attempt = 3;
        return false;
    }

    private bool TryLoadFrom(string path)
    {
        try
        {
            if (!File.Exists(path))
                return false;
            string text = File.ReadAllText(path);
            if (string.IsNullOrWhiteSpace(text))
                return false;
            Settings? loaded = JsonSerializer.Deserialize(text, SettingsJsonContext.Default.Settings);
            if (loaded is null)
                return false;
            // A property initializer does NOT survive a literal null in the file: System.Text.Json
            // writes the null straight over `= new()`. A hand-edited settings.json carrying
            // "ShortcutBindings": null therefore hands every reader a null dictionary, and the
            // first one is App.RegisterHotkeys inside OnStartup — which takes the tray icon, the
            // welcome bubble and the startup command down with it. Normalize once, here, where
            // every load path already funnels through.
            loaded.ShortcutBindings ??= new();
            loaded.SavedColors ??= new();
            loaded.EditorPinnedTools ??= new();
            loaded.EditorPinDock ??= "Left";
            loaded.EditorToolKeyBindings ??= new();
            Current = loaded;
            return true;
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to load settings from {path}", ex);
            return false;
        }
    }

    /// <summary>
    /// Writes the settings file. Returns false when nothing reached disk — a refused save, a
    /// locked or read-only file, a full drive. The failure is still logged and never thrown:
    /// callers on the capture path must not die of it. But it IS reported, because Settings
    /// has no OK button any more — a checkbox commits the moment it is ticked, so a swallowed
    /// failure leaves the control looking applied and the preference gone.
    /// </summary>
    public bool Save()
    {
        bool saved = SaveQuietly();
        Changed?.Invoke();
        return saved;
    }

    /// <summary>
    /// Writes the file without raising <see cref="Changed"/>. For pure runtime state that no
    /// subscriber acts on -- the saved colour palette, say. Changed re-registers all eleven
    /// global hotkeys, so eyedropping a colour and closing the editor briefly dropped every
    /// one of them, and tripped the "Some hotkeys unavailable" path if another app grabbed
    /// one in the gap.
    /// </summary>
    public bool SaveQuietly()
    {
        bool saved = false;
        try
        {
            saved = GuardSave();
            if (saved)
                WriteAtomically(JsonSerializer.Serialize(Current, SettingsJsonContext.Default.Settings));
        }
        catch (Exception ex)
        {
            saved = false;
            Log.Error("Failed to save settings", ex);
        }
        return saved;
    }

    /// <inheritdoc cref="Save"/>
    public async Task<bool> SaveAsync()
    {
        string json = JsonSerializer.Serialize(Current, SettingsJsonContext.Default.Settings);
        bool saved = false;
        try
        {
            saved = GuardSave();
            if (saved)
                await Task.Run(() => WriteAtomically(json));
        }
        catch (Exception ex)
        {
            saved = false;
            Log.Error("Failed to save settings", ex);
        }
        Changed?.Invoke();
        return saved;
    }

    /// <summary>Pre-save safety: refuse saves before Load(), and preserve an unreadable-but-
    /// existing settings file once before it can be overwritten.</summary>
    private bool GuardSave()
    {
        if (!_loaded)
        {
            Log.Error("Settings save refused: Save() called before Load() — writing now would replace the user's settings with defaults");
            return false;
        }
        if (_preserveBeforeNextSave && !_unreadablePrimaryPreserved)
        {
            try
            {
                string keep = FilePath + $".corrupt-{DateTime.Now:yyyyMMdd-HHmmss}";
                File.Copy(FilePath, keep, overwrite: false);
                Log.Info($"Preserved unreadable settings file as {Path.GetFileName(keep)}");
            }
            catch (Exception ex)
            {
                Log.Error("Failed to preserve unreadable settings file (saving anyway)", ex);
            }
            _unreadablePrimaryPreserved = true;
        }
        return true;
    }

    // Atomic write + two backup generations: write to a temp file, rotate .bak -> .bak2 and
    // current -> .bak, then atomically move temp over the real file. Two generations mean two
    // consecutive bad saves still leave a good copy — a single .bak proved insufficient (two
    // quick saves after a bad load cycled the user's data out of existence).
    private void WriteAtomically(string json)
    {
        Directory.CreateDirectory(Dir);
        string tmp = FilePath + ".tmp";
        File.WriteAllText(tmp, json);
        if (File.Exists(FilePath))
        {
            try
            {
                if (File.Exists(FilePath + ".bak"))
                    File.Copy(FilePath + ".bak", FilePath + ".bak2", overwrite: true);
                File.Copy(FilePath, FilePath + ".bak", overwrite: true);
            }
            catch (Exception ex) { Log.Error("Failed to back up settings before save", ex); }
        }
        File.Move(tmp, FilePath, overwrite: true);
    }
}

/// <summary>One pinned editor tool: its kind and the settings it arms with (Survey pinnedTools.js).</summary>
public sealed class PinnedToolSetting
{
    public string Kind { get; set; } = "";
    public string? StrokeColor { get; set; }
    public double? StrokeOpacity { get; set; }
    public double? StrokeWidth { get; set; }
    public string? FillColor { get; set; }
    public double? FillOpacity { get; set; }
    public string? LineStyle { get; set; }
}
