using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using WinShot.Core;

namespace WinShot.SettingsUi;

// Only executable global hotkeys are shown. Eight have dedicated Settings fields; the rest
// ride in Settings.ShortcutBindings, keyed by the same ids App.BindableCommands dispatches.
// Bindings for actions this build does not know about survive saves untouched, and are never
// presented as working shortcuts.
public partial class SettingsWindow
{
    private sealed class ShortcutDef
    {
        public string Key = "";
        public string Label = "";
        public string ValidatorLabel = "";
        public Func<Settings, string> Get = null!;
        public Action<Settings, string> Set = null!;
    }

    private sealed class ShortcutSection
    {
        public string Title = "";
        public ShortcutDef[] Items = Array.Empty<ShortcutDef>();
    }

    private readonly Dictionary<string, HotkeyBox> _shortcutBoxes = new();
    private ShortcutSection[] _shortcutCatalog = Array.Empty<ShortcutSection>();
    private bool _shortcutBoxesLoaded;

    private static ShortcutDef Real(
        string key, string label, string validatorLabel,
        Func<Settings, string> get, Action<Settings, string> set) =>
        new() { Key = key, Label = label, ValidatorLabel = validatorLabel, Get = get, Set = set };

    /// <summary>
    /// A command with no dedicated Settings field, bound through the existing
    /// <see cref="Settings.ShortcutBindings"/> dictionary. Unbound actions are simply
    /// absent from it, which is how the eight original hotkeys keep their own fields
    /// without a schema change per command added here.
    /// </summary>
    private static ShortcutDef Bound(string key, string label, string validatorLabel) =>
        new()
        {
            Key = key,
            Label = label,
            ValidatorLabel = validatorLabel,
            Get = s => s.ShortcutBindings.TryGetValue(key, out string? gesture) ? gesture : "",
            Set = (s, v) =>
            {
                if (string.IsNullOrWhiteSpace(v))
                    s.ShortcutBindings.Remove(key);
                else
                    s.ShortcutBindings[key] = v;
            },
        };

    /// <summary>The complete list of shortcuts registered and dispatched by App.xaml.cs.</summary>
    private static ShortcutSection[] BuildShortcutCatalog() =>
    [
        new ShortcutSection { Title = "Capture", Items =
        [
            Real("all-in-one", "All-in-one", "All-in-one capture",
                 s => s.HotkeyAllInOne, (s, v) => s.HotkeyAllInOne = v),
            Real("capture-area", "Capture region", "Capture region",
                 s => s.HotkeyCaptureRegion, (s, v) => s.HotkeyCaptureRegion = v),
            Real("capture-previous", "Capture previous region", "Repeat previous region",
                 s => s.HotkeyCapturePrevious, (s, v) => s.HotkeyCapturePrevious = v),
            Real("capture-fullscreen", "Capture fullscreen", "Capture fullscreen",
                 s => s.HotkeyCaptureFullscreen, (s, v) => s.HotkeyCaptureFullscreen = v),
            Real("capture-window", "Capture window", "Capture window",
                 s => s.HotkeyCaptureWindow, (s, v) => s.HotkeyCaptureWindow = v),
            Bound("capture-window-background", "Capture window with background", "Capture window with background"),
            Bound("capture-display", "Capture display", "Capture display"),
            Real("self-timer", "Capture fullscreen (self-timer)", "Self-timer capture",
                 s => s.HotkeySelfTimer, (s, v) => s.HotkeySelfTimer = v),
            Real("scrolling-capture", "Scrolling capture", "Scrolling capture",
                 s => s.HotkeyScrolling, (s, v) => s.HotkeyScrolling = v),
            Bound("scroll-horizontal", "Horizontal scrolling capture", "Horizontal scrolling capture"),
            Bound("scroll-up", "Upward scrolling capture", "Scrolling capture (upward)"),
            Real("capture-text", "Capture text", "Capture text (OCR)",
                 s => s.HotkeyOcr, (s, v) => s.HotkeyOcr = v),
        ]},
        new ShortcutSection { Title = "Recording", Items =
        [
            Real("record-screen", "Record screen", "Record screen",
                 s => s.HotkeyRecord, (s, v) => s.HotkeyRecord = v),
            Bound("record-display", "Record display", "Record display"),
        ]},
        new ShortcutSection { Title = "Tools", Items =
        [
            Real("measure", "Measure on screen", "Measure on screen",
                 s => s.HotkeyMeasure, (s, v) => s.HotkeyMeasure = v),
            Real("pick-color", "Pick screen color", "Pick screen color",
                 s => s.HotkeyPickColor, (s, v) => s.HotkeyPickColor = v),
            Real("pin-toggle-visibility", "Toggle pins visibility", "Toggle pins visibility",
                 s => s.HotkeyPinToggleVisibility, (s, v) => s.HotkeyPinToggleVisibility = v),
            Real("pin-close-all", "Close all pins", "Close all pins",
                 s => s.HotkeyPinCloseAll, (s, v) => s.HotkeyPinCloseAll = v),
            Real("pin-last", "Pin last screenshot", "Pin last screenshot",
                 s => s.HotkeyPinLast, (s, v) => s.HotkeyPinLast = v),
            Bound("pin-to-screen", "Pin an image to the screen", "Pin an image to the screen"),
            Bound("unlock-pins", "Unlock pinned windows", "Unlock pinned windows"),
            Bound("toggle-desktop-icons", "Hide or show desktop icons", "Hide or show desktop icons"),
        ]},
        new ShortcutSection { Title = "App", Items =
        [
            Real("history", "Capture History", "Capture history",
                 s => s.HotkeyHistory, (s, v) => s.HotkeyHistory = v),
            Real("load-clipboard", "Open clipboard image", "Open clipboard image",
                 s => s.HotkeyLoadClipboard, (s, v) => s.HotkeyLoadClipboard = v),
            Bound("open-image", "Open image", "Open image"),
            Bound("restore-last", "Restore recently closed", "Restore recently closed"),
            Bound("settings", "Settings", "Settings"),
            Bound("about", "About WinShot", "About WinShot"),
        ]},
    ];

    private IEnumerable<ShortcutDef> AllShortcutDefs() =>
        _shortcutCatalog.SelectMany(section => section.Items);

    private const string ShortcutHelp = "Press the desired key combination. Clear the field to disable this shortcut.";
    private readonly Dictionary<HotkeyBox, Border> _shortcutWarnings = new();

    private void BuildShortcutsTab()
    {
        _shortcutCatalog = BuildShortcutCatalog();
        var sepStyle = (Style)FindResource("GroupSep");
        var titleStyle = (Style)FindResource("CardTitle");
        var cardStyle = (Style)FindResource("Card");
        var rowStyle = (Style)FindResource("Row");
        var clearStyle = (Style)FindResource("ClearShortcut");
        var labelStyle = (Style)FindResource("RowLabel");
        int tabIndex = 100;
        foreach (var section in _shortcutCatalog)
        {
            var rows = new StackPanel();
            ShortcutsHost.Children.Add(new TextBlock { Style = titleStyle, Text = section.Title });
            ShortcutsHost.Children.Add(new Border { Style = cardStyle, Child = rows });
            foreach (var item in section.Items)
            {
                if (rows.Children.Count > 0)
                    rows.Children.Add(new Rectangle { Style = sepStyle });
                var row = new DockPanel { Style = rowStyle };
                var box = new HotkeyBox { Width = 212, TabIndex = tabIndex++ };
                AutomationProperties.SetName(box, $"{item.Label} shortcut");
                AutomationProperties.SetHelpText(box, ShortcutHelp);
                _shortcutBoxes[item.Key] = box;

                var clear = new Button { Style = clearStyle, TabIndex = tabIndex++, Visibility = Visibility.Hidden };
                AutomationProperties.SetName(clear, $"Clear {item.Label} shortcut");
                clear.ToolTip = "Clear shortcut";
                clear.Click += (_, _) =>
                {
                    // Leave capture mode before clearing, or losing focus restores the old chord.
                    clear.Focus();
                    box.Clear();
                    RefreshInlineHotkeyConflicts();
                };
                box.TextChanged += (_, _) =>
                    clear.Visibility = box.Text.Length == 0 ? Visibility.Hidden : Visibility.Visible;

                var warning = new Border
                {
                    Background = (Brush)FindResource("SurfaceAltBrush"),
                    CornerRadius = new CornerRadius(6),
                    VerticalAlignment = VerticalAlignment.Center,
                    Padding = new Thickness(7, 3, 7, 3),
                    Margin = new Thickness(0, 0, 10, 0),
                    Visibility = Visibility.Collapsed,
                    Child = new TextBlock
                    {
                        Text = "Conflict",
                        Foreground = ErrorBrush,
                        FontSize = (double)FindResource("TextCaption"),
                        FontWeight = FontWeights.SemiBold,
                    },
                };
                _shortcutWarnings.Add(box, warning);
                foreach (FrameworkElement control in new FrameworkElement[] { clear, box, warning })
                {
                    DockPanel.SetDock(control, Dock.Right);
                    row.Children.Add(control);
                }
                row.Children.Add(new TextBlock { Style = labelStyle, Width = double.NaN, Text = item.Label });
                rows.Children.Add(row);
            }
        }
    }

    private void LoadShortcutBoxes() => LoadShortcutBoxes(_settings.Current);

    /// <param name="s">The snapshot to read from — a pristine Settings when "Restore
    /// defaults" is resetting the Shortcuts tab, the live one otherwise.</param>
    private void LoadShortcutBoxes(Settings s)
    {
        foreach (var def in AllShortcutDefs())
            if (_shortcutBoxes.TryGetValue(def.Key, out var box))
                box.Text = def.Get(s);
        _shortcutBoxesLoaded = true;
    }

    private void SaveShortcutBoxes(Settings s)
    {
        if (!_shortcutBoxesLoaded)
        {
            Log.Info("SaveShortcutBoxes skipped: boxes not loaded from settings (guard against hotkey wipe)");
            return;
        }

        foreach (var def in AllShortcutDefs())
        {
            if (!_shortcutBoxes.TryGetValue(def.Key, out var box)) continue;
            def.Set(s, NormalizeForCompare(box.Text));
        }
        // Each Bound() def writes only its own key, so bindings for actions this build does
        // not know about survive untouched and stay available to a future version without
        // being advertised as executable today.
    }

    private HotkeyBox[] RealHotkeyBoxes() =>
        AllShortcutDefs().Select(d => _shortcutBoxes[d.Key]).ToArray();

    private HotkeyAssignmentValidator.Field[] CreateHotkeyFields()
    {
        var s = _settings.Current;
        return AllShortcutDefs()
            .Select(d => new HotkeyAssignmentValidator.Field(d.ValidatorLabel, _shortcutBoxes[d.Key], d.Get(s)))
            .ToArray();
    }
}
