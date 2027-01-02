using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using WinShot.Core;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Ocr;

internal partial class OcrResultCard : Window
{
    private readonly DispatcherTimer _dismiss = new();
    private readonly HotkeyManager _keys = new();
    private readonly bool _manual;
    private TimeSpan _remaining;
    private long _startedAt;
    internal bool CountingDown => _dismiss.IsEnabled;

    internal static string TitleFor(string text, bool copied) =>
        text.Length == 0 ? "No text found" : copied ? "Text copied" : "Text captured";

    internal OcrResultCard(string text, bool copied, int seconds, Func<string, Task> copy, Action? open = null)
    {
        InitializeComponent();
        _manual = seconds == 0;
        _remaining = TimeSpan.FromSeconds(seconds is 3 or 8 ? seconds : 5);
        string[] lines = text.ReplaceLineEndings("\n").Split('\n');
        Heading.Text = TitleFor(text, copied);
        Preview.Text = text.Length == 0 ? "Try selecting a larger area." : text;
        int characters = text.ReplaceLineEndings("\n").Length;
        Counts.Text = $"{characters:N0} {(characters == 1 ? "character" : "characters")}  ·  {lines.Length:N0} {(lines.Length == 1 ? "line" : "lines")}";
        if (text.Length == 0) Counts.Visibility = Actions.Visibility = Visibility.Collapsed;
        if (open is null) Open.Visibility = Visibility.Collapsed;
        Open.Click += (_, _) =>
        {
            try { open?.Invoke(); Close(); }
            catch (Exception ex) { Log.Error("Could not open link", ex); Heading.Text = "Couldn’t open link"; }
        };
        Dismiss.Click += (_, _) => Close();
        Copy.Click += async (_, _) => await CopyAsync(Copy, text);
        OneLine.Click += async (_, _) => await CopyAsync(OneLine,
            string.Join(" ", lines.Select(l => l.Trim()).Where(l => l.Length != 0)));
        async Task CopyAsync(Button button, string value)
        {
            if (!button.IsEnabled) return;
            button.IsEnabled = false;
            var label = button.Content;
            try { await copy(value); button.Content = "Copied"; }
            catch (Exception ex) { Log.Error("OCR copy failed", ex); button.Content = "Retry"; }
            var reset = new DispatcherTimer(DispatcherPriority.Normal, Dispatcher) { Interval = TimeSpan.FromSeconds(1) };
            reset.Tick += (_, _) =>
            {
                reset.Stop();
                button.Content = label;
                button.IsEnabled = true;
            };
            reset.Start();
        }

        _dismiss.Tick += (_, _) => Close();
        Face.MouseEnter += (_, _) => Hover(true);
        Face.MouseLeave += (_, _) => Hover(false);
        Loaded += (_, _) =>
        {
            _keys.Register("Escape", Close);
            Hover(Face.IsMouseOver);
        };
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape) { e.Handled = true; Close(); } };
        Closed += (_, _) => { _dismiss.Stop(); _keys.Dispose(); };
    }

    internal void Hover(bool inside)
    {
        if (_manual || inside != _dismiss.IsEnabled) return;
        if (inside)
        {
            _dismiss.Stop();
            _remaining -= TimeSpan.FromMilliseconds(Environment.TickCount64 - _startedAt);
            return;
        }
        _startedAt = Environment.TickCount64;
        _dismiss.Interval = _remaining > TimeSpan.Zero ? _remaining : TimeSpan.FromMilliseconds(1);
        _dismiss.Start();
    }

    internal void ShowAt(SD.Point point)
    {
        var work = WF.Screen.FromPoint(point).WorkingArea;
        var handle = new WindowInteropHelper(this).EnsureHandle();
        Scrolling.CaptureExclusion.Apply(handle);
        // Move to the destination monitor before measuring the final physical size.
        Position(handle, work.Left, work.Top);
        void Place()
        {
            var dpi = System.Windows.Media.VisualTreeHelper.GetDpi(this);
            Position(handle, work.Right - (int)Math.Ceiling((ActualWidth + 4) * dpi.DpiScaleX),
                work.Bottom - (int)Math.Ceiling((ActualHeight + 4) * dpi.DpiScaleY));
        }
        SizeChanged += (_, _) => Place();
        Show();
        Place();
    }

    private static void Position(IntPtr handle, int x, int y) =>
        SetWindowPos(handle, IntPtr.Zero, x, y, 0, 0, 0x0015);

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int width, int height, uint flags);
}
