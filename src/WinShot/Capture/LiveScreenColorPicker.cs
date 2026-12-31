using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using WinShot.Core;
using WinShot.Recording;
using WinShot.Scrolling;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Capture;

/// <summary>A cursor-sized picker. Only the zoom grid reads a patch of desktop pixels.</summary>
internal sealed class LiveScreenColorPicker : IDisposable
{
    private readonly WF.Timer _sampleTimer = new() { Interval = 15 };
    private readonly ScreenPixelTile _tile = new();
    private AlphaOverlayWindow.ReusableFrame? _frame;
    private readonly Popup _window;
    private TaskCompletionSource<Pick>? _completion;
    private SD.Rectangle _monitor;
    private double _scale;
    private SD.Point _pointer;
    private SD.Point _framePosition;
    private PreviewLayout _lastLayout;
    private SD.Color? _lastColor;
    private LivePickerInput? _input;
    private bool _zoom;

    internal readonly record struct Pick(bool Available, SD.Color? Color, SD.Point? Point = null, bool CopyCmyk = false);
    private readonly record struct PreviewLayout(SD.Size Size, SD.Rectangle Label, SD.Point Point, bool Zoom, double Scale);

    public LiveScreenColorPicker()
    {
        _window = new Popup(this);
        _sampleTimer.Tick += (_, _) =>
        {
            _sampleTimer.Stop();
            RefreshSample();
        };
    }

    internal void Prepare()
    {
        if (_completion is not null)
            return;
        _window.Prepare();
        _tile.Prepare();
        using var bitmap = new SD.Bitmap(119, 33, PixelFormat.Format32bppPArgb);
        using var graphics = SD.Graphics.FromImage(bitmap);
        ScreenColorPreview.DrawLabel(graphics, new SD.Rectangle(SD.Point.Empty, bitmap.Size), SD.Color.Black, 1);
        using var transparent = new SD.Bitmap(1, 1, PixelFormat.Format32bppPArgb);
        AlphaOverlayWindow.PresentFrame(_window.Handle, transparent, SD.Point.Empty);
    }

    internal Task<Pick> PickAsync()
    {
        long start = System.Diagnostics.Stopwatch.GetTimestamp();
        var completion = new TaskCompletionSource<Pick>(TaskCreationOptions.RunContinuationsAsynchronously);
        _completion = completion;
        _zoom = false;
        _monitor = SD.Rectangle.Empty;
        _tile.Reset();
        _lastColor = null;
        try
        {
            if (!_tile.Prepare())
                Finish(new Pick(false, null));
            else
            {
                _window.Prepare();
                _input = new LivePickerInput(_window.Handle);
                if (_input.Attached)
                {
                    int ready = (int)System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                    if (!RefreshSample())
                        Finish(new Pick(false, null));
                    else
                        _window.Show();
                    int opened = (int)System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds;
                    if (opened > 80)
                        Log.Info($"Perf live color picker open: setup={ready} preview and show={opened - ready} ms");
                }
                else
                    Finish(new Pick(false, null));
            }
        }
        catch
        {
            Finish(new Pick(false, null));
            throw;
        }
        return completion.Task;
    }

    private void FollowPointer()
    {
        SD.Point pointer = WF.Cursor.Position;
        if (_completion is null || _pointer == pointer)
            return;
        _sampleTimer.Start();
    }

    private bool HandleMessage(ref WF.Message m)
    {
        if (_input is not null)
        {
            switch (m.Msg)
            {
                case LivePickerInput.Move:
                    _input.MoveHandled();
                    FollowPointer();
                    return true;
                case LivePickerInput.Confirm:
                case LivePickerInput.ConfirmCmyk:
                    long packed = m.WParam.ToInt64();
                    SD.Point point = m.LParam == IntPtr.Zero
                        ? new SD.Point(unchecked((int)packed), (int)(packed >> 32))
                        : WF.Cursor.Position;
                    // Confirm the color already visible in the swatch. If the click beat
                    // the next preview frame, read the exact clicked pixel live.
                    var picked = point == _pointer ? _lastColor ?? _tile.Confirm(point) : _tile.Confirm(point);
                    if (picked is SD.Color color)
                        Finish(new Pick(true, color, point, m.Msg == LivePickerInput.ConfirmCmyk));
                    return true;
                case LivePickerInput.Cancel:
                    Finish(new Pick(true, null));
                    return true;
                case LivePickerInput.ToggleZoom:
                    _zoom = !_zoom;
                    _window.ApplyCursor();
                    RefreshSample();
                    return true;
                case 0x0020: // WM_SETCURSOR
                    _window.ApplyCursor();
                    m.Result = new IntPtr(1);
                    return true;
            }
        }
        if (m.Msg == 0x007e) // WM_DISPLAYCHANGE
        {
            Finish(new Pick(true, null));
            _tile.Dispose();
        }
        return false;
    }

    internal void Cancel() => Finish(new Pick(true, null));

    private void Finish(Pick result)
    {
        if (_completion is not { } completion)
            return;
        _completion = null;
        _input?.Dispose();
        _input = null;
        _sampleTimer.Stop();
        _window.Hide();
        _frame?.Dispose();
        _frame = null;
        completion.SetResult(result);
    }

    private (SD.Rectangle Bounds, PreviewLayout Layout) Place(SD.Point point)
    {
        if (!_monitor.Contains(point))
        {
            _monitor = WF.Screen.FromPoint(point).Bounds;
            _scale = RecordingMonitorDpi.ScaleFor(_monitor);
        }
        var local = new SD.Point(point.X - _monitor.X, point.Y - _monitor.Y);
        var label = ScreenColorPreview.Bounds(_monitor.Size, local, _scale);
        int cursorRadius = RecordingMonitorDpi.Px(28, _scale);
        var lens = _zoom
            ? FastSelectorLoupeRenderer.InkBounds(ScreenColorZoom.Arrange(local, _scale).Bounds, _scale)
            : new SD.Rectangle(local.X - cursorRadius, local.Y - cursorRadius, 2 * cursorRadius + 1, 2 * cursorRadius + 1);
        var bounds = SD.Rectangle.Union(label, lens);
        bounds.Intersect(new SD.Rectangle(SD.Point.Empty, _monitor.Size));
        label.Offset(-bounds.X, -bounds.Y);
        var pointInFrame = new SD.Point(local.X - bounds.X, local.Y - bounds.Y);
        bounds.Offset(_monitor.Location);
        return (bounds, new PreviewLayout(bounds.Size, label, pointInFrame, _zoom, _scale));
    }

    private bool RefreshSample()
    {
        if (_completion is null)
            return false;
        var pointer = WF.Cursor.Position;
        var (bounds, layout) = Place(pointer);
        var sampled = _lastColor is null && !_zoom
            ? _tile.FirstPixel(pointer)
            : _tile.Sample(pointer, _monitor, _zoom ? FastSelectorLoupeRenderer.Cells / 2 : 0);
        if (sampled is not SD.Color color)
            return false;
        if (!_zoom && _lastColor == color && _lastLayout == layout)
        {
            _pointer = pointer;
            MovePreview(bounds.Location);
            return true;
        }

        _frame ??= new AlphaOverlayWindow.ReusableFrame();
        bool presented = false;
        if (_frame.Begin(bounds.Size) is { } graphics)
        {
            DrawPreview(graphics, layout, pointer, color);
            presented = _frame.Present(_window.Handle, bounds.Size, bounds.Location);
        }
        if (!presented)
        {
            using var bitmap = new SD.Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppPArgb);
            using (var fallback = SD.Graphics.FromImage(bitmap))
                DrawPreview(fallback, layout, pointer, color);
            presented = AlphaOverlayWindow.PresentFrame(_window.Handle, bitmap, bounds.Location);
        }
        if (!presented)
            return false;
        _pointer = pointer;
        _framePosition = bounds.Location;
        _lastLayout = layout;
        _lastColor = color;
        return true;
    }

    private void DrawPreview(SD.Graphics graphics, PreviewLayout layout, SD.Point pointer, SD.Color color)
    {
        if (_zoom)
            DrawZoom(graphics, layout, pointer);
        else
        {
            using var hotSpot = new SD.SolidBrush(SD.Color.FromArgb(1, 0, 0, 0));
            int radius = RecordingMonitorDpi.Px(28, layout.Scale);
            graphics.FillRectangle(hotSpot, layout.Point.X - radius, layout.Point.Y - radius, 2 * radius + 1, 2 * radius + 1);
        }
        ScreenColorPreview.DrawLabel(graphics, layout.Label, color, layout.Scale);
    }

    private void DrawZoom(SD.Graphics target, PreviewLayout layout, SD.Point pointer)
    {
        var area = _tile.Bounds;
        var point = new SD.Point(pointer.X - area.X, pointer.Y - area.Y);
        ScreenColorZoom.Draw(target, ScreenColorZoom.Arrange(layout.Point, layout.Scale), _tile.Bitmap!, point,
            new SD.Rectangle(SD.Point.Empty, area.Size), layout.Scale);
    }

    private void MovePreview(SD.Point point)
    {
        if (point == _framePosition)
            return;
        _window.Move(point);
        _framePosition = point;
    }

    public void Dispose()
    {
        Finish(new Pick(true, null));
        _sampleTimer.Dispose();
        _tile.Dispose();
        _window.DestroyHandle();
    }

    /// <summary>A native layered popup avoids WinForms restoring stale bounds on show and DPI changes.</summary>
    private sealed class Popup(LiveScreenColorPicker picker) : WF.NativeWindow
    {
        internal void Prepare()
        {
            if (Handle != IntPtr.Zero)
                return;
            CreateHandle(new WF.CreateParams
            {
                Caption = "WinShot Color Preview",
                Style = unchecked((int)0x80000000), // WS_POPUP
                ExStyle = 0x08080088, // NOACTIVATE | LAYERED | TOOLWINDOW | TOPMOST
                Width = 1,
                Height = 1,
            });
            CaptureExclusion.Apply(Handle);
        }

        internal void Show() => ShowWindow(Handle, 4); // SW_SHOWNOACTIVATE
        internal void Hide() { if (Handle != IntPtr.Zero) ShowWindow(Handle, 0); }
        internal void Move(SD.Point point) => SetWindowPos(Handle, IntPtr.Zero, point.X, point.Y,
            0, 0, 0x0001 | 0x0004 | 0x0010); // NOSIZE | NOZORDER | NOACTIVATE
        internal void ApplyCursor() => SetCursor((picker._zoom ? SelectorCursors.Blank : WF.Cursors.Cross).Handle);

        protected override void WndProc(ref WF.Message message)
        {
            if (!picker.HandleMessage(ref message))
                base.WndProc(ref message);
        }

        [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr window, int command);
        [DllImport("user32.dll")] private static extern IntPtr SetCursor(IntPtr cursor);
        [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr window, IntPtr after,
            int x, int y, int width, int height, uint flags);
    }
}
